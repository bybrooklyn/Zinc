//! DSpine2's kernels, one call each.
const std = @import("std");
const hal = @import("../../../hardware/hal.zig");
const dspine2 = @import("../dspine2.zig");
const Ptr = dspine2.Ptr;
const H = dspine2.H;
const B = dspine2.B;
const eps = dspine2.eps;
const DSpine2 = dspine2.DSpine2;

pub fn toBf(x: []const f32, out: []u8) void {
    for (x, 0..) |v, i| std.mem.writeInt(u16, out[2 * i ..][0..2], @import("../../../../model_files/packages/safetensors.zig").f32ToBf16(v), .little);
}

pub fn go(d: *DSpine2, f: hal.Func, grid: [3]u32, block: u32, args: anytype) !void {
    var vals: [args.len][8]u8 align(8) = undefined;
    var p: [args.len]?*anyopaque = undefined;
    inline for (args, 0..) |a, i| {
        var v = a;
        const bytes = std.mem.asBytes(&v);
        @memcpy(vals[i][0..bytes.len], bytes);
        p[i] = &vals[i];
    }
    try d.gpu.launch(f, grid, .{ block, 1, 1 }, 0, &p);
}

pub fn flat(n: usize) [3]u32 {
    return .{ @intCast((n + 255) / 256), 1, 1 };
}

pub fn at(p: Ptr, floats_in: usize) Ptr {
    return p + 4 * floats_in;
}

/// out = x / rms(x) * w for rows of `width` (w repeats every `wmod` rows).
pub fn norm(d: *DSpine2, x: Ptr, w: Ptr, out: Ptr, rows: usize, width: usize, wmod: usize) !void {
    try d.go(d.kn.rms, .{ @intCast(rows), 1, 1 }, 1024, .{ x, w, out, @as(u32, @intCast(width)), eps, @as(u32, @intCast(wmod)) });
}

/// norm for rows of H whose next multiply reads them: their int8 copy in the same launch.
pub fn normQ(d: *DSpine2, x: Ptr, w: Ptr, out: Ptr, rows: usize) !void {
    const q = (try d.gpu.rowsQ(out, H, rows)) orelse return d.norm(x, w, out, rows, H, 1);
    try d.go(d.kn.rms_q, .{ @intCast(rows), 1, 1 }, 1024, .{ x, w, out, q.xq, q.xs, @as(u32, H), eps, @as(u32, 1), @as(u32, 1) });
}

pub fn silu(d: *DSpine2, x: Ptr, n: usize) !void {
    try d.go(d.kn.silu, flat(n), 256, .{ x, @as(u32, @intCast(n)) });
}

pub fn axpy(d: *DSpine2, x: Ptr, y: Ptr, out: Ptr, k: f32, n: usize) !void {
    try d.go(d.kn.axpy, flat(n), 256, .{ x, y, out, k, @as(u32, @intCast(n)) });
}

/// g = silu(g) * u
pub fn mul(d: *DSpine2, g: Ptr, u: Ptr, n: usize) !void {
    try d.go(d.kn.mul, flat(n), 256, .{ g, u, @as(u32, @intCast(n)) });
}

/// mul for `rows` rows of `width` that the next multiply reads: their int8 copy in the same launch.
pub fn mulRows(d: *DSpine2, g: Ptr, u: Ptr, width: usize, rows: usize) !void {
    const n = rows * width;
    const q = (try d.gpu.rowsQ(g, width, rows)) orelse return d.mul(g, u, n);
    try d.go(d.kn.mul_q, .{ @intCast((n / 64 + 7) / 8), 1, 1 }, 256, .{ g, u, q.xq, q.xs, @as(u32, @intCast(n)) });
}

pub fn conv(d: *DSpine2, x: Ptr, base: Ptr, side: u32, out: Ptr, add: bool) !void {
    const u = struct {
        fn f(v: u32) u32 {
            return v;
        }
    }.f;
    try d.go(d.kn.conv, flat(B * H), 256, .{ x, d.b.dyn, base, out, u(H), u(16), u(2), u(B), u(B), side, u(512), @as(u32, @intFromBool(add)) });
}
