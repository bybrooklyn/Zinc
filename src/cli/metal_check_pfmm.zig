//! `zn metal-check`'s lines for mm_q8q8m: over mm_q8q8 on the same int8 tokens, at sizes that end
//! inside a tile and on one, with outputs wider than the rows.
const std = @import("std");
const mc = @import("metal_check.zig");
const B = @import("../gpu/hal.zig").Backend;

/// `dw` holds `rows` int8 rows of `cols` columns.
pub fn check(c: *mc.Ctx, dw: u64, cols: usize, rows: usize) !void {
    const wide = rows + 3;
    for ([_]usize{ 32, 70, 128, 200 }) |n| {
        const x = try c.randf(n * cols);
        const dx = try mc.up(f32, x);
        const dq = try B.alloc(n * cols);
        const ds = try B.alloc(n * cols / 64 * 4);
        const dy = try B.alloc(n * wide * 4);
        try c.run("k_quant_x", .{ @intCast((n * cols / 64 + 7) / 8), 1, 1 }, .{ 256, 1, 1 }, 0, .{ dx, dq, ds, @as(u32, @intCast(n * cols)) });
        const args = .{ dw, dq, ds, dy, @as(u32, @intCast(rows)), @as(u32, @intCast(cols)), @as(u32, @intCast(n)), @as(u32, @intCast(wide)) };
        try c.poison(dy, n * wide * 4);
        try c.run("mm_q8q8", .{ @intCast((rows * 32 + 255) / 256), @intCast((n + 7) / 8), 1 }, .{ 256, 1, 1 }, 0, args);
        const want = try c.down(f32, dy, n * wide);
        try c.poison(dy, n * wide * 4);
        try c.run("mm_q8q8m", .{ @intCast((n + 63) / 64), @intCast((rows + 63) / 64), 1 }, .{ 128, 1, 1 }, 0, args);
        const got = try c.down(f32, dy, n * wide);
        // (the places between two tokens' rows are not written)
        for (0..n) |t| {
            @memset(want[t * wide + rows ..][0 .. wide - rows], 0);
            @memset(got[t * wide + rows ..][0 .. wide - rows], 0);
        }
        var name: [32]u8 = undefined;
        try c.report(std.fmt.bufPrint(&name, "mm_q8q8m, {d} tokens", .{n}) catch unreachable, want, got, 1e-4);
        for ([_]u64{ dx, dq, ds, dy }) |d| B.free(d);
    }
}
