//! tcq3r (quant_tcq3r.h): the packed bytes of a fixed example, and the encoder against the reference decoder.
const std = @import("std");
const t = std.testing;
const builtin = @import("builtin");

const c = struct {
    extern "c" fn zinc_tcq3r_encode(tries: c_int, t: [*]const f32, w: [*]const f32, cm: ?[*]const f32, d: usize, v: [*]const f32, codes: [*]u8, scales: [*]u16, ss: usize, e: [*]f32) f32;
    extern "c" fn zinc_tcq3r_pack_row(codes: [*]const u8, r: usize, tile: [*]u8) void;
    extern "c" fn zinc_tcq3r_scale_bits(h: u16, state: c_uint) u16;
    extern "c" fn zinc_tcq3r_row_codes(tile: [*]const u8, scale: u16, rr: usize, out: [*]u8) void;
};
/// The encoder is in this build.
const encodes = builtin.cpu.arch == .x86_64 and std.Target.x86.featureSetHas(builtin.cpu.features, .avx512f);

const Lcg = struct {
    x: u32 = 1,
    fn next(l: *Lcg) u32 {
        l.x = l.x *% 1103515245 +% 12345;
        return l.x >> 16;
    }
};

test "tcq3r: the example of the format's note packs to the same 400 bytes and decodes to the same levels" {
    var l: Lcg = .{};
    var tile: [384]u8 = @splat(0);
    var scales: [8]u16 = undefined;
    for (0..8) |r| {
        var codes: [128]u8 = undefined;
        for (&codes) |*v| v.* = @intCast(l.next() & 7);
        const state = l.next() & 63;
        scales[r] = c.zinc_tcq3r_scale_bits(@intCast(0x2C00 + (l.next() & 1023)), state);
        c.zinc_tcq3r_pack_row(&codes, r, &tile);
    }
    try t.expectEqual(@as(u16, 0xae2d), scales[0]);
    try t.expectEqualSlices(u8, &.{ 0x4c, 0xbf, 0x11, 0xf6 }, tile[0..4]);
    var h = std.crypto.hash.Md5.init(.{});
    h.update(&tile);
    h.update(std.mem.sliceAsBytes(&scales)); // (little-endian machines only, as the file)
    var sum: [16]u8 = undefined;
    h.final(&sum);
    try t.expectEqualStrings("16662a14d04b77b9262885fe34c0d443", &std.fmt.bytesToHex(sum, .lower));
    var got: [128]u8 = undefined;
    c.zinc_tcq3r_row_codes(&tile, scales[1], 1, &got);
    for ([_]i32{ 21, 119, -21, -103, 59, 21, -91, 21, 119, 21, -119, -21, 39, -189, 119, 119 }, got[0..16]) |want, g| try t.expectEqual(want, 2 * @as(i32, g) - 255);
}

test "tcq3r: decoded tiles are the encoder's values, its error is right, and feedback lowers it" {
    if (!encodes) return @import("../../../tests/testkit.zig").skip("the encoder needs AVX-512", .{});
    const G = 128;
    const d = 2 * G; // the second group: a stride other than the group
    var prng = std.Random.DefaultPrng.init(5);
    const rnd = prng.random();
    const a = t.allocator;
    const w = try a.alloc(f32, 16 * d);
    defer a.free(w);
    for (w) |*x| x.* = rnd.floatNorm(f32) * 0.02;
    const cm = try a.alloc(f32, G * d); // C: strict upper, falling off a column's distance
    defer a.free(cm);
    for (0..G) |i| for (0..d) |j| {
        cm[i * d + j] = if (j > i) 0.6 * @as(f32, @floatCast(@exp(-0.3 * @as(f64, @floatFromInt(j - i))))) * (rnd.float(f32) - 0.3) else 0;
    };
    var v: [G]f32 = undefined;
    for (&v) |*x| x.* = 0.5 + rnd.float(f32);
    var tg: [16 * G]f32 = undefined;
    for (0..16) |r| @memcpy(tg[r * G ..][0..G], w[r * d ..][0..G]);
    @memset(tg[3 * G ..][0..G], 0); // a zero row
    @memset(w[3 * d ..][0..G], 0);
    var codes: [16 * G]u8 = undefined;
    var sc: [16 * 2]u16 = undefined;
    const e = try a.alloc(f32, 16 * d);
    defer a.free(e);
    // the weighted error of the values in e under C's feedback: what GPTQ minimizes
    const cost = struct {
        fn f(er: []const f32, cc: []const f32, vv: []const f32) f64 {
            var s: f64 = 0;
            for (0..16) |r| for (0..G) |j| {
                var x: f64 = er[r * d + j];
                for (0..j) |i| x += @as(f64, er[r * d + i]) * cc[i * d + j];
                s += vv[j] * x * x;
            };
            return s;
        }
    }.f;
    var last: [3]f64 = undefined;
    for ([_]c_int{ 0, 1, 5 }, &last) |tries, *out| { // 0: no feedback
        const ret = c.zinc_tcq3r_encode(@max(tries, 1), &tg, w.ptr, if (tries > 0) cm.ptr else null, d, &v, &codes, &sc, 2, e.ptr);
        for (0..16) |r| {
            var tile: [384]u8 = @splat(0xAA);
            c.zinc_tcq3r_pack_row(codes[r * G ..].ptr, r % 8, &tile);
            var q: [G]u8 = undefined;
            c.zinc_tcq3r_row_codes(&tile, sc[r * 2], r % 8, &q);
            const s: f32 = @as(f16, @bitCast(sc[r * 2] & 0x7FE0));
            for (0..G) |k| {
                const val = s * (@as(f32, @floatFromInt(q[k])) - 127.5);
                try t.expectApproxEqAbs(w[r * d + k] - val, e[r * d + k], 2e-9);
            }
        }
        out.* = cost(e, cm, &v);
        if (tries > 0) try t.expectApproxEqRel(out.*, @as(f64, ret), 1e-3);
    }
    var energy: f64 = 0;
    for (tg) |x| energy += @as(f64, x) * x;
    try t.expect(last[0] < 0.05 * energy); // (rounding alone, seen through C)
    try t.expect(last[1] < last[0]); // feedback pays
    try t.expect(last[2] <= last[1] * 1.0001); // more scales tried never cost
}
