//! GPTQ onto the experts file's row trellises: tcq3r (quant/quant_tcq3r.h) and tcq4 (quant/quant_tcq4.h). Group by
//! group as gptq.solve, but a row's 128 columns are one path, and each path carries its own errors along.
const std = @import("std");
const builtin = @import("builtin");
const la = @import("linalg.zig");
const gptq = @import("gptq.zig");
const xmat = @import("xmat.zig");
const Options = @import("gptq_layer.zig").Options;
const Kind = xmat.Kind;

const G = 128;
const R = 16; // rows an encoder call takes

/// The encoders are in this build.
pub const ok = builtin.cpu.arch == .x86_64 and std.Target.x86.featureSetHas(builtin.cpu.features, .avx512f);

extern "c" fn zinc_tcq3r_encode(tries: c_int, t: [*]const f32, w: [*]const f32, c: ?[*]const f32, d: usize, v: [*]const f32, codes: [*]u8, scales: [*]u16, ss: usize, e: [*]f32) f32;
extern "c" fn zinc_tcq3r_pack_row(codes: [*]const u8, r: usize, tile: [*]u8) void;
extern "c" fn zinc_trellis4_real(tries: c_int, t: [*]const f32, w: [*]const f32, c: ?[*]const f32, d: usize, v: [*]const f32, out: [*]f32, codes: [*]u8, scales: [*]u16) f32;
extern "c" fn zinc_tcq4_nibbles(entries: [*]const u8, nib: [*]u8) void;

/// Quantize w [rows x d] from hsum (X^T X over n rows, lower) blended with `avg` as quantWH does, for any n: the prior
/// stands in for missing tokens. Writes tiles and scales as the kernels read them; e gets w - q. Returns in-sample
/// [||W X^T||^2, ||E X^T||^2].
pub fn quant(gpa: std.mem.Allocator, kind: Kind, rows: usize, d: usize, w: []const f32, n: usize, avg: ?[]const f32, o: Options, hsum: []const f32, e: []f32, tiles: []u8, sc: []u16) ![2]f64 {
    if (!ok) return error.TrellisNeedsAvx512;
    if (d % G != 0 or rows % R != 0) return error.UnsupportedShape;
    const h = try gpa.alloc(f32, d * d);
    defer gpa.free(h);
    const s = try gpa.alloc(f32, 128 * d + d + rows * G);
    defer gpa.free(s);
    const v = s[128 * d ..][0..d];
    const prior: f32 = if (avg != null) o.prior else 0;
    const inv = 1 / @max(@as(f32, @floatFromInt(n)) + prior, 1);
    var damp = o.damp;
    for (0..5) |a| {
        for (h, hsum[0 .. d * d]) |*x, y| x.* = y;
        if (avg) |m| for (h, m[0 .. d * d]) |*x, y| {
            x.* += prior * y;
        };
        for (h) |*x| x.* *= inv;
        if (a == 4) for (0..d) |i| for (0..d) |j| {
            if (i != j) h[i * d + j] = 0; // still indefinite: the diagonal alone
        };
        gptq.prepare(h, d, damp, s[0 .. 128 * d], v) catch {
            if (a < 3) damp *= 10;
            continue;
        };
        solve(kind, o.row_tries, rows, d, w, h, v, e, s[128 * d + d ..], tiles, sc);
        break;
    } else return error.NotPositiveDefinite;
    const hsym = try gpa.alloc(f32, d * d);
    defer gpa.free(hsym);
    const ybuf = try gpa.alloc(f32, 64 * d);
    defer gpa.free(ybuf);
    return gptq.outErrH(rows, d, w, e, hsum, hsym, ybuf);
}

/// quant from the inputs x [n x d].
pub fn quantX(gpa: std.mem.Allocator, kind: Kind, rows: usize, d: usize, w: []const f32, x: []const f32, n: usize, avg: ?[]const f32, o: Options, e: []f32, tiles: []u8, sc: []u16) ![2]f64 {
    const h = try gpa.alloc(f32, d * d);
    defer gpa.free(h);
    const xt = try gpa.alloc(f32, d * @max(n, 1));
    defer gpa.free(xt);
    gptq.gram(x, n, d, xt, h);
    return quant(gpa, kind, rows, d, w, n, avg, o, h, e, tiles, sc);
}

/// c, v: gptq.prepare's. t: rows * 128 scratch.
fn solve(kind: Kind, tries: u8, rows: usize, d: usize, w: []const f32, c: []const f32, v: []const f32, e: []f32, t: []f32, tiles: []u8, sc: []u16) void {
    const ng = d / G;
    const tb = kind.tileBytes();
    for (0..ng) |g| {
        const b0 = g * G;
        for (0..rows) |r| @memcpy(t[r * G ..][0..G], w[r * d + b0 ..][0..G]);
        if (g > 0) la.gemm(rows, G, b0, 1, e.ptr, d, c.ptr + b0, d, t.ptr, G);
        var r0: usize = 0;
        while (r0 < rows) : (r0 += R) {
            var codes: [R * G]u8 = undefined;
            var ss: [R]u16 = undefined;
            const wp = w.ptr + r0 * d + b0;
            const cp = c.ptr + b0 * d + b0;
            if (kind == .tcq3r) {
                _ = zinc_tcq3r_encode(tries, t.ptr + r0 * G, wp, cp, d, v.ptr + b0, &codes, &ss, 1, e.ptr + r0 * d + b0);
            } else {
                var q: [R * G]f32 = undefined;
                var entries: [R * G]u8 = undefined;
                _ = zinc_trellis4_real(2, t.ptr + r0 * G, wp, cp, d, v.ptr + b0, &q, &entries, &ss);
                for (0..R) |r| {
                    zinc_tcq4_nibbles(entries[r * G ..].ptr, codes[r * G ..].ptr);
                    for (0..G) |j| e[(r0 + r) * d + b0 + j] = wp[r * d + j] - (if (ss[r] == 0) 0 else q[r * G + j]);
                }
            }
            for (0..R / 8) |half| {
                const rt = (r0 + 8 * half) / 8 * ng + g;
                const rows8 = codes[half * 8 * G ..][0 .. 8 * G];
                const tile = tiles[rt * tb ..][0..tb];
                if (kind == .tcq3r) {
                    for (0..8) |r| zinc_tcq3r_pack_row(rows8[r * G ..].ptr, r, tile.ptr);
                } else xmat.pack(.q4, @ptrCast(rows8), tile); // (Q4's tile, a nibble a column)
                @memcpy(sc[rt * 8 ..][0..8], ss[half * 8 ..][0..8]);
            }
        }
    }
}
