//! e^x of the processor's gates and softmaxes, one number or eight at a time with the same bits, and
//! the same bits on every system. The method is musl's expf (MIT licence), which Zig's own library
//! brings too: wrong by less than one unit in the last place. A call for each number is slow (half a
//! million of them a token), and which library answers @exp is up to the linker.
const std = @import("std");
const math = @import("math.zig");

pub const n = 8;
pub const V = @Vector(n, f32);
const U = @Vector(n, u32);
const I = @Vector(n, i32);

inline fn all(x: f32) V {
    return @splat(x);
}

/// Every |x| under 87: no overflow, no subnormal result, no NaN.
pub inline fn plain(x: V) bool {
    const h: U = @as(U, @bitCast(x)) & @as(U, @splat(0x7fff_ffff));
    return @reduce(.And, h < @as(U, @splat(0x42ae_0000)));
}

/// one() where `plain` holds.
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

/// e^x of one number.
pub fn one(x: f32) f32 {
    if (x != x) return x;
    if (x >= 88.722839) return std.math.inf(f32);
    if (x <= -103.972084) return 0;
    const m = @abs(x);
    if (m <= 0x1p-13) return 1 + x;
    var k: i32 = 0;
    if (m > @as(f32, @bitCast(@as(u32, 0x3eb1_7218)))) {
        k = if (x < 0) -1 else 1;
        if (m > @as(f32, @bitCast(@as(u32, 0x3f85_1592)))) k = @intFromFloat(@as(f32, 1.4426950216e+0) * x + @as(f32, if (x < 0) -0.5 else 0.5));
    }
    const fk: f32 = @floatFromInt(k);
    const hi = x - fk * @as(f32, 6.9314575195e-1);
    const lo = fk * @as(f32, 1.4286067653e-6);
    const r = hi - lo;
    const rr = r * r;
    const c = r - rr * (@as(f32, 1.6666625440e-1) + rr * @as(f32, -2.7667332906e-3));
    const y = 1 + (r * c / (2 - c) - lo + hi);
    if (m < 87) return @bitCast(@as(i32, @bitCast(y)) + (k << 23)); // only its exponent changes
    return std.math.scalbn(y, k);
}

pub fn exp(x: V) V {
    if (plain(x)) return mid(x);
    var y: [n]f32 = x;
    for (&y) |*v| v.* = one(v.*);
    return y;
}

/// math.sigmoid.
pub inline fn sigmoid(x: V) V {
    return all(1) / (all(1) + exp(-x));
}

/// x[i] = math.sigmoid(x[i])
pub fn sigmoidAll(x: []f32) void {
    var i: usize = 0;
    while (i + n <= x.len) : (i += n) {
        x[i..][0..n].* = sigmoid(x[i..][0..n].*);
    }
    for (x[i..]) |*v| v.* = math.sigmoid(v.*);
}

/// y[i] *= math.sigmoid(gate[i])
pub fn gateBy(y: []f32, gate: []const f32) void {
    var i: usize = 0;
    while (i + n <= y.len) : (i += n) {
        y[i..][0..n].* = @as(V, y[i..][0..n].*) * sigmoid(gate[i..][0..n].*);
    }
    for (y[i..], gate[i..]) |*v, g| v.* *= math.sigmoid(g);
}

/// x[i] = math.silu(x[i])
pub fn siluAll(x: []f32) void {
    var i: usize = 0;
    while (i + n <= x.len) : (i += n) {
        const v: V = x[i..][0..n].*;
        x[i..][0..n].* = v * sigmoid(v);
    }
    for (x[i..]) |*v| v.* = math.silu(v.*);
}

/// s[i] = one(s[i] - max)
pub fn expSub(s: []f32, max: f32) void {
    var i: usize = 0;
    while (i + n <= s.len) : (i += n) {
        s[i..][0..n].* = exp(@as(V, s[i..][0..n].*) - all(max));
    }
    for (s[i..]) |*v| v.* = one(v.* - max);
}

test "expv: eight at a time have the bits of one at a time, and on Linux and macOS those of @exp as Zig brings it" {
    // every 97th float below 104, both signs: about 23 million
    var u: u64 = 0;
    while (u + n * 97 < 0x42d0_0000) : (u += n * 97) for ([_]u32{ 0, 0x8000_0000 }) |s| {
        var x: [n]f32 = undefined;
        for (&x, 0..) |*v, i| v.* = @bitCast(@as(u32, @intCast(u + i * 97)) | s);
        const y: [n]u32 = @bitCast(exp(x));
        for (x, y) |v, got| if (got != @as(u32, @bitCast(one(v))) or (libs and got != @as(u32, @bitCast(@exp(v))))) {
            std.debug.print("e^{x}: {x}, one at a time {x}, @exp {x}\n", .{ v, got, @as(u32, @bitCast(one(v))), @as(u32, @bitCast(@exp(v))) });
            return error.OtherBits;
        };
    };
}
/// Where a test program's @exp is known to be Zig's.
const libs = @import("builtin").os.tag == .linux;

test "expv: wrong by less than one unit in the last place" {
    var x: f32 = -87;
    var worst: f64 = 0;
    while (x < 88) : (x += 0.00317) {
        const want = @exp(@as(f64, x));
        const unit: f64 = @as(f64, std.math.nextAfter(f32, @floatCast(want), std.math.inf(f32))) - @as(f32, @floatCast(want));
        worst = @max(worst, @abs(@as(f64, one(x)) - want) / unit);
    }
    try std.testing.expect(worst < 1);
}

test "expv: too large, too small and no number, and the gates" {
    const x: [n]f32 = .{ 100, -100, -104, std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32), 1, -1 };
    const y: [n]f32 = exp(x);
    try std.testing.expect(std.math.isNan(y[3]) and y[0] == std.math.inf(f32) and y[4] == y[0] and y[2] == 0 and y[5] == 0 and y[1] > 0);
    var s = [_]f32{ 3, 2, -90, 1, 0.5, 3, -1, 2.5, 0, 1.5 };
    const was = s;
    expSub(&s, 3);
    for (was, s) |v, got| try std.testing.expectEqual(one(v - 3), got);
    var a = was;
    var b = was;
    sigmoidAll(&a);
    siluAll(&b);
    var c = was;
    gateBy(&c, &was);
    for (was, a, b, c) |v, g, l, m| {
        try std.testing.expectEqual(v * math.sigmoid(v), m);
        try std.testing.expectEqual(math.sigmoid(v), g);
        try std.testing.expectEqual(math.silu(v), l);
    }
}
