//! @exp of many f32 at once, bit for bit the scalar one of compiler_rt (musl's expf): each @exp is a
//! call, and half a million of them a token are the gates of the hyper connections and of the GDN.
//! Where @exp is another library's, the bits would be others: there `same` is false and all of it
//! stays scalar.
const std = @import("std");
const builtin = @import("builtin");
const math = @import("math.zig");

pub const n = 8;
pub const V = @Vector(n, f32);
const U = @Vector(n, u32);
const I = @Vector(n, i32);

/// Whether @exp is compiler_rt's here.
pub const same = builtin.os.tag.isDarwin() or builtin.os.tag == .linux;

inline fn all(x: f32) V {
    return @splat(x);
}

/// Every |x| under 87: no overflow, no subnormal result, no NaN.
inline fn plain(x: V) bool {
    const h: U = @as(U, @bitCast(x)) & @as(U, @splat(0x7fff_ffff));
    return @reduce(.And, h < @as(U, @splat(0x42ae_0000)));
}

/// expf where `plain` holds.
inline fn mid(x: V) V {
    const u: U = @bitCast(x);
    const h = u & @as(U, @splat(0x7fff_ffff));
    const neg = u >= @as(U, @splat(0x8000_0000));
    const far: I = @intFromFloat(all(1.4426950216e+0) * x + @select(f32, neg, all(-0.5), all(0.5)));
    const near = @select(i32, neg, @as(I, @splat(-1)), @as(I, @splat(1)));
    const none: I = @splat(0);
    const k = @select(i32, h > @as(U, @splat(0x3eb1_7218)), @select(i32, h > @as(U, @splat(0x3f85_1592)), far, near), none);
    const fk: V = @floatFromInt(k);
    const hi = x - fk * all(6.9314575195e-1);
    const lo = fk * all(1.4286067653e-6);
    const r = hi - lo;
    const rr = r * r;
    const c = r - rr * (all(1.6666625440e-1) + rr * all(-2.7667332906e-3));
    const y = all(1) + (r * c / (all(2) - c) - lo + hi);
    const two_k: I = @as(I, @bitCast(y)) +% (k << @splat(23)); // y is in [0.7, 1.5]: only its exponent changes
    return @select(f32, h > @as(U, @splat(0x3900_0000)), @as(V, @bitCast(two_k)), all(1) + x);
}

fn one(x: V) V {
    var y: [n]f32 = x;
    for (&y) |*v| v.* = @exp(v.*);
    return y;
}

pub fn exp(x: V) V {
    return if (same and plain(x)) mid(x) else one(x);
}

/// math.sigmoid.
pub inline fn sigmoid(x: V) V {
    return all(1) / (all(1) + exp(-x));
}

/// x[i] = math.sigmoid(x[i])
pub fn sigmoidAll(x: []f32) void {
    var i: usize = 0;
    if (same) while (i + n <= x.len) : (i += n) {
        x[i..][0..n].* = sigmoid(x[i..][0..n].*);
    };
    for (x[i..]) |*v| v.* = math.sigmoid(v.*);
}

/// x[i] = math.silu(x[i])
pub fn siluAll(x: []f32) void {
    var i: usize = 0;
    if (same) while (i + n <= x.len) : (i += n) {
        const v: V = x[i..][0..n].*;
        x[i..][0..n].* = v * sigmoid(v);
    };
    for (x[i..]) |*v| v.* = math.silu(v.*);
}

/// s[i] = @exp(s[i] - max)
pub fn expSub(s: []f32, max: f32) void {
    var i: usize = 0;
    if (same) while (i + n <= s.len) : (i += n) {
        s[i..][0..n].* = exp(@as(V, s[i..][0..n].*) - all(max));
    };
    for (s[i..]) |*v| v.* = @exp(v.* - max);
}

/// compiler_rt's expf in plain Zig, for the test on a system whose @exp is another.
fn musl(x_: f32) f32 {
    const h = @as(u32, @bitCast(x_)) & 0x7fff_ffff;
    const neg = x_ < 0;
    if (h <= 0x3900_0000) return 1 + x_;
    var k: i32 = 0;
    if (h > 0x3eb1_7218) k = if (h > 0x3f85_1592) @intFromFloat(@as(f32, 1.4426950216e+0) * x_ + @as(f32, if (neg) -0.5 else 0.5)) else if (neg) -1 else 1;
    const fk: f32 = @floatFromInt(k);
    const hi = x_ - fk * @as(f32, 6.9314575195e-1);
    const lo = fk * @as(f32, 1.4286067653e-6);
    const x = hi - lo;
    const xx = x * x;
    const c = x - xx * (@as(f32, 1.6666625440e-1) + xx * @as(f32, -2.7667332906e-3));
    return std.math.scalbn(1 + (x * c / (2 - c) - lo + hi), k);
}

test "expv: bit for bit the scalar exp, over all that a gate or a softmax can hold" {
    var u: u64 = 0;
    // every 97th float: about 23 million below 87, both signs
    while (u + n * 97 < 0x42ae_0000) : (u += n * 97) for ([_]u32{ 0, 0x8000_0000 }) |s| {
        var x: [n]f32 = undefined;
        for (&x, 0..) |*v, i| v.* = @bitCast(@as(u32, @intCast(u + i * 97)) | s);
        try std.testing.expect(plain(x));
        const y: [n]u32 = @bitCast(mid(x));
        for (x, y) |v, got| if (got != @as(u32, @bitCast(if (same) @exp(v) else musl(v)))) {
            std.debug.print("exp({x}): {x}\n", .{ v, got });
            return error.OtherBits;
        };
    };
}

test "expv: what is too large, too small or no number goes the scalar way" {
    const x: [n]f32 = .{ 100, -100, -104, std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32), 1, -1 };
    const y: [n]u32 = @bitCast(exp(x));
    for (x, y) |v, got| try std.testing.expectEqual(@as(u32, @bitCast(@exp(v))), got);
    var s = [_]f32{ 3, 2, -90, 1, 0.5, 3, -1, 2.5, 0, 1.5 };
    var want = s;
    for (&want) |*v| v.* = @exp(v.* - 3);
    expSub(&s, 3);
    try std.testing.expectEqualSlices(f32, &want, &s);
    var a = s;
    var b = s;
    sigmoidAll(&a);
    siluAll(&b);
    for (s, a, b) |v, g, l| {
        try std.testing.expectEqual(math.sigmoid(v), g);
        try std.testing.expectEqual(math.silu(v), l);
    }
}
