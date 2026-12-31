//! `zn metal-check`'s decode attention lines: every k_attn_* kernel against the CPU engine's own
//! functions (math.zig, indexer.zig, src/engine/kv_cache) and plain softmax attention in f64. Each kernel gets
//! the reference's inputs, not the kernel's before it, so a FAIL names the one that is wrong.
const std = @import("std");
const mc = @import("metal_check.zig");
const B = @import("../hal.zig").Backend;
const Dims = @import("../../attention/sparse/attn_dev.zig").Dims;
const indexer = @import("../../attention/sparse/indexer.zig");
const math = @import("../cpu/math.zig");
const nvfp4 = @import("../../kv_cache/nvfp4.zig");
const int8kv = @import("../../kv_cache/int8kv.zig");
const fp8 = @import("../../kv_cache/fp8.zig");
const st = @import("../../../model_files/packages/safetensors.zig");

pub const Fmt = enum {
    bf16,
    int8,
    nvfp4,

    pub fn rowBytes(f: Fmt, hd: usize) usize {
        return switch (f) {
            .bf16 => 2 * hd,
            .int8 => int8kv.rowBytes(hd),
            .nvfp4 => nvfp4.rowBytes(hd),
        };
    }
    pub fn encode(f: Fmt, x: []const f32, out: []u8) void {
        switch (f) {
            .bf16 => for (x, 0..) |v, i| std.mem.writeInt(u16, out[2 * i ..][0..2], st.f32ToBf16(v), .little),
            .int8 => int8kv.encodeRow(x, out),
            .nvfp4 => nvfp4.encodeRow(x, out),
        }
    }
    pub fn decode(f: Fmt, row: []const u8, out: []f32) void {
        switch (f) {
            .bf16 => for (out, 0..) |*o, i| {
                o.* = st.bf16ToF32(std.mem.readInt(u16, row[2 * i ..][0..2], .little));
            },
            .int8 => int8kv.decodeRow(row, out),
            .nvfp4 => nvfp4.decodeRow(row, out),
        }
    }
};

/// The real model's shape, one whose 8 groups fill up soon, and one with odd sizes.
pub const real: Dims = .{ .nh = 16, .nkv = 2, .hd = 256, .rot = 64, .ih = 4, .D = 128, .gsz = 4, .kb = 512, .eps = 1e-6 };
pub const small: Dims = .{ .nh = 8, .nkv = 2, .hd = 64, .rot = 16, .ih = 2, .D = 32, .gsz = 4, .kb = 8, .eps = 1e-6 };
pub const odd: Dims = .{ .nh = 3, .nkv = 1, .hd = 96, .rot = 32, .ih = 3, .D = 48, .gsz = 5, .kb = 13, .eps = 1e-6 };

pub fn U(x: usize) u32 {
    return @intCast(x);
}

/// PASS when every byte is the reference's.
pub fn bytes(c: *mc.Ctx, name: []const u8, want: []const u8, got: []const u8) !void {
    var bad: usize = 0;
    var first: usize = 0;
    for (want, got, 0..) |w, g, i| if (w != g) {
        if (bad == 0) first = i;
        bad += 1;
    };
    if (bad == 0) return c.report(name, &.{}, &.{}, 0);
    c.fails += 1;
    try c.out.print("FAIL {s: <22} {d} of {d} bytes differ, the first at {d}\n", .{ name, bad, want.len, first });
    try c.out.flush();
}

fn cat(a: std.mem.Allocator, kernel: []const u8, part: []const u8, what: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "{s}{s}{s} ({s})", .{ kernel, if (part.len > 0) " " else "", part, what });
}

fn zeros(comptime T: type, a: std.mem.Allocator, n: usize) ![]T {
    const z = try a.alloc(T, n);
    @memset(z, 0);
    return z;
}

/// The row encoders on ties, zero rows, underflow, infinities and NaN; NVFP4 back to BF16.
pub fn encoders(c: *mc.Ctx) !void {
    const rows = 48;
    inline for (.{ "k_nv4_rows", "k_nv4_rows", "k_i8_rows", "k_i8_rows", "k_attn_key8" }, .{ 256, 32, 256, 32, 128 }) |name, n| {
        const x = try c.randf(rows * n);
        for (0..rows) |i| {
            const s = std.math.pow(f32, 10, c.rnd.float(f32) * 6 - 3);
            for (x[i * n ..][0..n]) |*v| v.* *= s;
        }
        @memset(x[0..n], 0);
        x[n] = 2688; // NVFP4's row scale 1: E2M1 ties below
        for ([_]f32{ 0.25, 0.75, 1.25, 1.75, 2.5, 3.5, 5, 6 }, 0..) |v, i| {
            x[n + 16 + 2 * i] = v;
            x[n + 17 + 2 * i] = -v;
        }
        x[2 * n] = 1e4;
        @memset(x[2 * n + 16 ..][0..16], 1e-6);
        x[3 * n + 3] = std.math.inf(f32);
        x[3 * n + 5] = std.math.nan(f32);
        x[3 * n + 7] = -std.math.inf(f32);
        const key = comptime std.mem.eql(u8, name, "k_attn_key8");
        const f: Fmt = if (comptime std.mem.eql(u8, name, "k_nv4_rows")) .nvfp4 else .int8;
        const rb = if (key) fp8.rowBytes(n) else f.rowBytes(n);
        const want = try c.a.alloc(u8, rows * rb);
        for (0..rows) |i| {
            const src = x[i * n ..][0..n];
            const dst = want[i * rb ..][0..rb];
            if (key) fp8.encodeRow(src, dst) else f.encode(src, dst);
        }
        const d = try B.alloc(want.len);
        try c.poison(d, want.len);
        try c.run(name, .{ rows, 1, 1 }, .{ 128, 1, 1 }, 0, .{ try mc.up(f32, x), d, U(n) });
        try bytes(c, name, want, try c.down(u8, d, want.len));
        if (f != .nvfp4) continue;
        const b16 = try c.a.alloc(u16, rows * n);
        var row: [n]f32 = undefined;
        for (0..rows) |i| {
            nvfp4.decodeRow(want[i * rb ..][0..rb], &row);
            for (row, b16[i * n ..][0..n]) |v, *h| h.* = st.f32ToBf16(v);
        }
        const db = try B.alloc(b16.len * 2);
        try c.poison(db, b16.len * 2);
        try c.run("k_nv4_to_16", .{ U((rows * n / 2 + 255) / 256), 1, 1 }, .{ 256, 1, 1 }, 0, .{ try mc.up(u8, want), db, @as(u64, rows), U(n), U(0) });
        try bytes(c, "k_nv4_to_16", std.mem.sliceAsBytes(b16), try c.down(u8, db, b16.len * 2));
    }
}

/// Softmax attention of the heads [nh][hd] of q over the token rows `rows` of K and V, times
/// sigmoid(gate): what attend and combine come to.
pub fn attention(a: std.mem.Allocator, m: Dims, f: Fmt, K: []const u8, V: []const u8, rows: []const usize, q: []const f32, gate: []const f32, out: []f32) !void {
    const rb = f.rowBytes(m.hd);
    const kv = try a.alloc(f32, 2 * rows.len * m.hd);
    defer a.free(kv);
    const k = kv[0 .. rows.len * m.hd];
    const v = kv[rows.len * m.hd ..];
    const w = try a.alloc(f64, rows.len);
    defer a.free(w);
    const rep = m.nh / m.nkv;
    for (0..m.nkv) |g| {
        for (rows, 0..) |t, i| {
            f.decode(K[(t * m.nkv + g) * rb ..][0..rb], k[i * m.hd ..][0..m.hd]);
            f.decode(V[(t * m.nkv + g) * rb ..][0..rb], v[i * m.hd ..][0..m.hd]);
        }
        for (g * rep..(g + 1) * rep) |h| {
            var top: f64 = -std.math.inf(f64);
            for (w, 0..) |*s, i| {
                var d: f64 = 0;
                for (q[h * m.hd ..][0..m.hd], k[i * m.hd ..][0..m.hd]) |x, y| d += @as(f64, x) * y;
                s.* = d / @sqrt(@as(f64, @floatFromInt(m.hd)));
                top = @max(top, s.*);
            }
            var sum: f64 = 0;
            for (w) |*s| {
                s.* = @exp(s.* - top);
                sum += s.*;
            }
            for (out[h * m.hd ..][0..m.hd], gate[h * m.hd ..][0..m.hd], 0..) |*o, z, i| {
                var acc: f64 = 0;
                for (w, 0..) |s, r| acc += s * v[r * m.hd + i];
                o.* = @floatCast(acc / sum / (1 + @exp(-@as(f64, z))));
            }
        }
    }
}

/// The rows token n_tok - 1 sees: its groups' tokens, then the open tail.
pub fn visible(a: std.mem.Allocator, m: Dims, sel: []const u32, n_tok: usize) ![]usize {
    var r: std.ArrayList(usize) = .empty;
    for (sel) |g| for (0..m.gsz) |i| try r.append(a, g * m.gsz + i);
    for (n_tok / m.gsz * m.gsz..n_tok) |t| try r.append(a, t);
    return r.items;
}

/// x normed by w, its first rot values rotated.
pub fn normRope(m: Dims, x: []f32, w: []const f32, cos: []const f32, sin: []const f32) void {
    math.rmsNorm(x, w, m.eps);
    math.rotate(x[0..m.rot], cos, sin);
}

pub fn angles(pos: usize, cos: []f32, sin: []f32) void {
    for (cos, sin, 0..) |*co, *si, i| {
        const t = @as(f64, @floatFromInt(pos)) * std.math.pow(f64, 1e4, -@as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(cos.len)));
        co.* = @floatCast(@cos(t));
        si.* = @floatCast(@sin(t));
    }
}

/// The mirror's index keys: rows of f32, or of FP8 with what they decode to beside.
const Keys = struct {
    f8: bool,
    D: usize,
    vals: []f32, // what the scores see
    rows: []u8, // as the mirror holds them

    fn rowBytes(k: Keys) usize {
        return if (k.f8) fp8.rowBytes(k.D) else 4 * k.D;
    }
    fn put(k: Keys, g: usize, x: []const f32) void {
        const rb = k.rowBytes();
        const row = k.rows[g * rb ..][0..rb];
        const v = k.vals[g * k.D ..][0..k.D];
        if (k.f8) {
            fp8.encodeRow(x, row);
            fp8.decodeRow(row, v);
        } else {
            @memcpy(row, std.mem.sliceAsBytes(x));
            @memcpy(v, x);
        }
    }
};

/// n tokens after n0 random ones; `round`: the draft round's kernels, all tokens in one launch.
fn tokens(c: *mc.Ctx, comptime f: Fmt, m: Dims, n0: usize, n: usize, f8: bool, round: bool) !void {
    const a = c.a;
    const qd = m.nh * m.hd;
    const kvd = m.nkv * m.hd;
    const iqo = 2 * qd + 2 * kvd;
    const iqn = m.ih * m.D;
    const pw = iqo + iqn + m.D;
    const sw = kvd + 2 * m.D;
    const mw = 4 + 2 * m.rot;
    const r2 = m.rot / 2;
    const rb = f.rowBytes(m.hd);
    const ng = (n0 + n + 8) / m.gsz / 8 * 8 + 8;
    const cap = ng * m.gsz;

    // the state before: K, V, the closed groups' keys (some equal: ties), the open group's sum
    const kv = [2][]u8{ try zeros(u8, a, cap * m.nkv * rb), try zeros(u8, a, cap * m.nkv * rb) };
    for (kv) |t| {
        const x = try c.randf(n0 * kvd);
        for (0..n0 * m.nkv) |i| f.encode(x[i * m.hd ..][0..m.hd], t[i * rb ..][0..rb]);
    }
    var keys: Keys = .{ .f8 = f8, .D = m.D, .vals = try zeros(f32, a, ng * m.D), .rows = &.{} };
    keys.rows = try zeros(u8, a, ng * keys.rowBytes());
    const past = try c.randf((n0 / m.gsz) * m.D);
    for (0..n0 / m.gsz) |g| keys.put(g, past[(if (g >= 5 and g < 9) 3 else g) * m.D ..][0..m.D]);
    const tail = try c.randf(m.D);
    if (n0 % m.gsz == 0) @memset(tail, 0);
    const norms = try c.randf(2 * m.hd + 2 * m.D);
    for (norms) |*x| x.* = 1 + 0.1 * x.*;
    const proj = try c.randf(n * pw);
    const metas = try zeros(f32, a, n * mw);
    for (0..n) |t| {
        const me = metas[t * mw ..][0..mw];
        const p = n0 + t;
        me[0] = @bitCast(U(p + 1));
        angles(p, me[4..][0..r2], me[4 + r2 ..][0..r2]);
        angles(p - p % m.gsz, me[4 + 2 * r2 ..][0..r2], me[4 + 3 * r2 ..][0..r2]);
    }
    const dK = try mc.up(u8, kv[0]);
    const dV = try mc.up(u8, kv[1]);
    const dG = try mc.up(u8, keys.rows);
    const dT = try mc.up(f32, tail);
    const dN = try mc.up(f32, norms);
    const dM = try mc.up(f32, metas);
    const dP = try mc.up(f32, proj);

    // the reference, token by token
    const q = try a.alloc(f32, n * qd);
    const gate = try a.alloc(f32, n * qd);
    const out = try a.alloc(f32, n * qd);
    const iq = try a.alloc(f32, n * iqn);
    const stage = try zeros(u32, a, n * sw);
    const scores = try zeros(f32, a, n * ng);
    const sel = try zeros(u32, a, n * m.kb);
    for (0..n) |t| {
        const p = n0 + t;
        const me = metas[t * mw ..][0..mw];
        const cos = me[4..][0..r2];
        const sin = me[4 + r2 ..][0..r2];
        const x = proj[t * pw ..][0..pw];
        for (0..m.nh) |h| {
            const qh = q[t * qd + h * m.hd ..][0..m.hd];
            @memcpy(qh, x[h * 2 * m.hd ..][0..m.hd]);
            @memcpy(gate[t * qd + h * m.hd ..][0..m.hd], x[(h * 2 + 1) * m.hd ..][0..m.hd]);
            normRope(m, qh, norms[0..m.hd], cos, sin);
        }
        const sb = std.mem.sliceAsBytes(stage[t * sw ..][0..sw]);
        for (kv, 0..) |table, i| for (0..m.nkv) |h| {
            const row = try a.dupe(f32, x[2 * qd + i * kvd + h * m.hd ..][0..m.hd]);
            if (i == 0) normRope(m, row, norms[m.hd..][0..m.hd], cos, sin);
            const e = table[(p * m.nkv + h) * rb ..][0..rb];
            f.encode(row, e);
            @memcpy(sb[(i * m.nkv + h) * rb ..][0..rb], e);
        };
        const iqt = iq[t * iqn ..][0..iqn];
        @memcpy(iqt, x[iqo..][0..iqn]);
        for (0..m.ih) |h| normRope(m, iqt[h * m.D ..][0..m.D], norms[2 * m.hd ..][0..m.D], cos, sin);
        for (tail, x[iqo + iqn ..][0..m.D]) |*s, v| s.* += v;
        const g = (p + 1) / m.gsz;
        if ((p + 1) % m.gsz == 0) {
            const inv_g: f32 = 1.0 / @as(f32, @floatFromInt(m.gsz));
            for (tail) |*s| s.* *= inv_g;
            normRope(m, tail, norms[2 * m.hd + m.D ..][0..m.D], me[4 + 2 * r2 ..][0..r2], me[4 + 3 * r2 ..][0..r2]);
            @memcpy(stage[t * sw + kvd ..][0..m.D], @as([]const u32, @ptrCast(tail)));
            keys.put(g - 1, tail);
            @memset(tail, 0);
        }
        @memcpy(stage[t * sw + kvd + m.D ..][0..m.D], @as([]const u32, @ptrCast(tail)));
        const s = sel[t * m.kb ..][0..@min(g, m.kb)];
        if (g <= m.kb) {
            for (s, 0..) |*e, i| e.* = U(i);
        } else {
            const kp: [*]const f32 = keys.vals.ptr;
            indexer.scoreGroups(null, iqt, .flat(&kp, m.D, g), m.ih, m.D, scores[t * ng ..][0..g]);
            math.selectTopK(scores[t * ng ..][0..g], s);
        }
        try attention(a, m, f, kv[0], kv[1], try visible(a, m, s, p + 1), q[t * qd ..][0..qd], gate[t * qd ..][0..qd], out[t * qd ..][0..qd]);
    }
    const what = try std.fmt.allocPrint(a, "{s}{s}, {d} heads of {d}, {d}+{d} tokens", .{ @tagName(f), if (f8) " + fp8 keys" else "", m.nh, m.hd, n0, n });

    // prep: queries, rows, keys and the open group
    const dQ = try B.alloc(n * qd * 4);
    try c.poison(dQ, n * qd * 4);
    const dS = try mc.up(u32, try zeros(u32, a, n * sw));
    const flags: u32 = (if (f == .nvfp4) @as(u32, 1) else 0) | (if (f8) @as(u32, 2) else 0) | (if (f == .int8) @as(u32, 4) else 0);
    const heads = U(m.nh + m.nkv + m.ih + 1);
    const shape = .{ U(m.nh), U(m.nkv), U(m.hd), U(m.rot), U(m.ih), U(m.D), U(m.gsz), m.eps };
    const prep: []const u8 = if (round) "k_attn_prep_n" else if (flags == 0) "k_attn_prep" else "k_attn_prepq";
    if (round) {
        try c.run("k_attn_prep_n", .{ heads, U(n), 1 }, .{ 256, 1, 1 }, 0, .{ dP, dQ, dK, dV, dG, dT, dS, dM, dN } ++ shape ++ .{ U(rb), flags, U(n), U(pw), U(mw), U(sw) });
    } else for (0..n) |t| {
        const ps = .{ dP + t * pw * 4, dQ + t * qd * 4, dK, dV, dG, dT, dS + t * sw * 4, dM + t * mw * 4, dN } ++ shape;
        if (flags == 0) {
            try c.run("k_attn_prep", .{ heads, 1, 1 }, .{ 256, 1, 1 }, 0, ps);
        } else try c.run("k_attn_prepq", .{ heads, 1, 1 }, .{ 256, 1, 1 }, 0, ps ++ .{ U(rb), flags });
    }
    try c.report(try cat(a, prep, "q", what), q, try c.down(f32, dQ, q.len), 0);
    const after = try c.down(f32, dP, proj.len);
    const giq = try a.alloc(f32, iq.len);
    for (0..n) |t| @memcpy(giq[t * iqn ..][0..iqn], after[t * pw + iqo ..][0..iqn]);
    try c.report(try cat(a, prep, "index queries", what), iq, giq, 0);
    try bytes(c, try cat(a, prep, "K rows", what), kv[0], try c.down(u8, dK, kv[0].len));
    try bytes(c, try cat(a, prep, "V rows", what), kv[1], try c.down(u8, dV, kv[1].len));
    try bytes(c, try cat(a, prep, "group keys", what), keys.rows, try c.down(u8, dG, keys.rows.len));
    try c.report(try cat(a, prep, "open group", what), tail, try c.down(f32, dT, tail.len), 0);
    try bytes(c, try cat(a, prep, "staged rows", what), std.mem.sliceAsBytes(stage), try c.down(u8, dS, stage.len * 4));

    // the rest on the reference's values
    try B.upload(dK, kv[0], null);
    try B.upload(dV, kv[1], null);
    try B.upload(dG, keys.rows, null);
    try B.upload(dQ, std.mem.sliceAsBytes(q), null);
    for (0..n) |t| @memcpy(proj[t * pw + iqo ..][0..iqn], iq[t * iqn ..][0..iqn]);
    try B.upload(dP, std.mem.sliceAsBytes(proj), null);
    const inv: f32 = 1.0 / @sqrt(@as(f32, @floatFromInt(m.D)));
    const smem = U(4 * m.ih * (m.D + 64));
    const dC = try mc.up(f32, try zeros(f32, a, n * ng));
    const tiles = U((ng + 63) / 64);
    const sblock = [3]u32{ U(64 * m.ih), 1, 1 };
    const sk = .{ U(m.ih), U(m.D), U(m.gsz), U(m.kb), inv };
    if (round) {
        try c.run("k_attn_score_n", .{ tiles, U(n), 1 }, sblock, smem, .{ dG, dP, dM, dC } ++ sk ++ .{ U(pw), U(iqo), U(mw), U(ng), @as(u32, @intFromBool(f8)) });
    } else for (0..n) |t| {
        const ps = .{ dG, dP + (t * pw + iqo) * 4, dM + t * mw * 4, dC + t * ng * 4 } ++ sk;
        if (f8) try c.run("k_attn_score8", .{ tiles, 1, 1 }, sblock, smem, ps) else try c.run("k_attn_score", .{ tiles, 1, 1 }, sblock, smem, ps);
    }
    try c.report(try cat(a, if (round) "k_attn_score_n" else if (f8) "k_attn_score8" else "k_attn_score", "", what), scores, try c.down(f32, dC, scores.len), 0);

    try B.upload(dC, std.mem.sliceAsBytes(scores), null);
    const dE = try mc.up(u32, try zeros(u32, a, sel.len));
    if (round) {
        try c.run("k_attn_topk_n", .{ U(n), 1, 1 }, .{ 1024, 1, 1 }, 0, .{ dC, dM, dE, U(m.gsz), U(m.kb), U(mw), U(ng) });
    } else for (0..n) |t| try c.run("k_attn_topk", .{ 1, 1, 1 }, .{ 1024, 1, 1 }, 0, .{ dC + t * ng * 4, dM + t * mw * 4, dE + t * m.kb * 4, U(m.gsz), U(m.kb) });
    try bytes(c, try cat(a, if (round) "k_attn_topk_n" else "k_attn_topk", "", what), std.mem.sliceAsBytes(sel), try c.down(u8, dE, sel.len * 4));

    // attend and combine: one query head at a time, and the heads that share a K row together
    try B.upload(dE, std.mem.sliceAsBytes(sel), null);
    const vis = m.kb * m.gsz + m.gsz;
    const splits = @min(32, (vis + 63) / 64);
    const chunk = (vis + splits - 1) / splits;
    const qh: usize = if (f == .bf16) 2 else 4;
    const pairs = (m.nh / m.nkv) % qh == 0;
    const x = switch (f) {
        .bf16 => "",
        .int8 => "8",
        .nvfp4 => "4",
    };
    const scale: f32 = 1.0 / @sqrt(@as(f32, @floatFromInt(m.hd)));
    const part = m.nh * splits * (m.hd + 2) * 4;
    const dA = try B.alloc(n * part);
    const dO = try B.alloc(n * qd * 4);
    const rbs = if (f == .bf16) .{} else .{U(rb)};
    const ks = .{ U(m.nh), U(m.nkv), U(m.hd), U(m.gsz), U(m.kb), U(chunk), scale } ++ rbs;
    if (round) {
        if (!pairs) return;
        try c.poison(dA, n * part);
        try c.poison(dO, n * qd * 4);
        try c.run("k_attn_attend" ++ x ++ "_gqa_n", .{ U(m.nh / qh), U(splits), U(n) }, .{ 128, 1, 1 }, 0, .{ dQ, dK, dV, dE, dM, dA } ++ ks ++ .{U(mw)});
        try c.run("k_attn_combine_n", .{ U(m.nh), U(n), 1 }, .{ U(m.hd), 1, 1 }, 0, .{ dA, dP, dO, U(splits), U(m.nh), U(m.hd), U(pw) });
        return c.report(try cat(a, "k_attn_attend" ++ x ++ "_gqa_n + k_attn_combine_n", "", what), out, try c.down(f32, dO, out.len), 2e-5);
    }
    inline for (.{ false, true }) |shared| if (!shared or pairs) {
        const name = "k_attn_attend" ++ x ++ (if (shared) "_gqa" else "");
        try c.poison(dO, n * qd * 4);
        for (0..n) |t| {
            try c.poison(dA, part);
            try c.run(name, .{ U(if (shared) m.nh / qh else m.nh), U(splits), 1 }, .{ 128, 1, 1 }, 0, .{ dQ + t * qd * 4, dK, dV, dE + t * m.kb * 4, dM + t * mw * 4, dA } ++ ks);
            try c.run("k_attn_combine", .{ U(m.nh), 1, 1 }, .{ U(m.hd), 1, 1 }, 0, .{ dA, dP + t * pw * 4, dO + t * qd * 4, U(splits), U(m.hd) });
        }
        try c.report(try cat(a, name ++ " + k_attn_combine", "", what), out, try c.down(f32, dO, out.len), 2e-5);
    };
    if (m.hd % 64 != 0) return;
    // the last token's partials once more, with the int8 copy of the output
    const xq = try B.alloc(qd);
    const xs = try B.alloc(qd / 64 * 4);
    try c.poison(dO, qd * 4);
    try c.run("k_attn_combine_q", .{ U(m.nh), 1, 1 }, .{ U(m.hd), 1, 1 }, 0, .{ dA, dP + (n - 1) * pw * 4, dO, U(splits), U(m.hd), xq, xs });
    const o = try c.down(f32, dO, qd);
    try c.report(try cat(a, "k_attn_combine_q", "", what), out[(n - 1) * qd ..], o, 2e-5);
    const codes = try a.alloc(i8, qd);
    const scales = try a.alloc(f32, qd / 64);
    for (scales, 0..) |*s, g| {
        var top: f32 = 0;
        for (o[g * 64 ..][0..64]) |v| top = @max(top, @abs(v));
        s.* = top / 127;
        const to: f32 = if (top > 0) 127 / top else 0;
        for (o[g * 64 ..][0..64], codes[g * 64 ..][0..64]) |v, *w| w.* = @intFromFloat(std.math.copysign(fp8.rne(@abs(v * to)), v));
    }
    try bytes(c, try cat(a, "k_attn_combine_q", "int8", what), std.mem.sliceAsBytes(codes), try c.down(u8, xq, qd));
    try c.report(try cat(a, "k_attn_combine_q", "scales", what), scales, try c.down(f32, xs, scales.len), 0);
}

pub fn decode(c: *mc.Ctx) !void {
    inline for (.{ Fmt.bf16, Fmt.int8, Fmt.nvfp4 }) |f| {
        try tokens(c, f, small, 0, 6, false, false); // from nothing, the first group closing
        try tokens(c, f, small, 270, 5, false, false); // 67 and 68 groups, 8 of them picked: past a tile of 64 too
        try tokens(c, f, small, 270, 6, true, false);
        try tokens(c, f, small, 270, 6, true, true);
        try tokens(c, f, odd, 322, 7, false, false);
        try tokens(c, f, real, 2045, 6, f == .int8, true); // 511 and 512 groups: up to the budget
        try tokens(c, f, real, 2053, 4, false, false); // 513 and 514: the first that are picked
        try tokens(c, f, real, 2200, 5, false, true);
    }
}

test "bytes: one that differs fails the check and is named" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var c: mc.Ctx = .{ .out = &out.writer, .mod = undefined, .a = std.testing.allocator, .rnd = undefined };
    try bytes(&c, "same", "abcd", "abcd");
    try std.testing.expectEqual(@as(usize, 0), c.fails);
    try bytes(&c, "other", "abcd", "abXd");
    try std.testing.expectEqual(@as(usize, 1), c.fails);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "PASS same") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "1 of 4 bytes differ, the first at 2") != null);
}

test "attention: one visible row gives that row's values, gated" {
    const a = std.testing.allocator;
    const m: Dims = .{ .nh = 2, .nkv = 1, .hd = 32, .rot = 8, .ih = 1, .D = 8, .gsz = 4, .kb = 2, .eps = 1e-6 };
    var v: [2 * 32]f32 = undefined;
    for (&v, 0..) |*x, i| x.* = @floatFromInt(i);
    var kv: [2 * 64]u8 = undefined;
    Fmt.bf16.encode(&v, &kv);
    const q: [64]f32 = @splat(0.5);
    const gate: [64]f32 = @splat(0);
    var out: [64]f32 = undefined;
    try attention(a, m, .bf16, &kv, &kv, &.{1}, &q, &gate, &out);
    for (0..32) |i| try std.testing.expectApproxEqAbs(v[32 + i] / 2, out[i], 1e-6);
}
