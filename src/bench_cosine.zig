//! bench-vision's cosine, apart from it: a file may sit in one module only.
const std = @import("std");

pub fn cosine(x: []const f32, y: []const f32) f64 {
    var ab: f64 = 0;
    var aa: f64 = 0;
    var bb: f64 = 0;
    for (x, y) |p, q| {
        ab += p * q;
        aa += p * p;
        bb += q * q;
    }
    return ab / @sqrt(aa * bb);
}

test "bench-vision cosine: parallel, anti-parallel, orthogonal and empty" {
    const t = std.testing;
    // Identical and scaled vectors are 1 (scale-invariant), opposite is -1.
    try t.expectApproxEqAbs(@as(f64, 1), cosine(&.{ 1, 2, 3 }, &.{ 1, 2, 3 }), 1e-12);
    try t.expectApproxEqAbs(@as(f64, 1), cosine(&.{ 1, 2, 3 }, &.{ 2, 4, 6 }), 1e-12);
    try t.expectApproxEqAbs(@as(f64, -1), cosine(&.{ 1, 2, 3 }, &.{ -1, -2, -3 }), 1e-12);
    // Orthogonal axes are 0.
    try t.expectEqual(@as(f64, 0), cosine(&.{ 1, 0 }, &.{ 0, 1 }));
    try t.expectApproxEqAbs(@as(f64, 0.96), cosine(&.{ 3, 4 }, &.{ 4, 3 }), 1e-12); // 24 / (5*5)
    // Empty and zero vectors divide 0/0: NaN, which the --check printout would show.
    try t.expect(std.math.isNan(cosine(&.{}, &.{})));
    try t.expect(std.math.isNan(cosine(&.{ 0, 0 }, &.{ 1, 2 })));
}
