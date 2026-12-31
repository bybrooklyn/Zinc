//! On a GPU that shares the RAM (Metal) a package's int8 matrices are read where their file is
//! mapped: the rows have the GPU's layout already, so a copy would hold the trunk twice (2.2 GB).
//! One buffer a matrix: Metal wires a whole buffer as soon as a kernel reads any of it. The
//! pages are the file's, never written: nothing may lend or restore such a matrix (Gpu.lend).
const std = @import("std");
const hal = @import("../hal.zig");
const Mat = @import("../cpu/mat.zig").Mat;

/// Smaller ones are copied. A buffer begins and ends at 16 KiB pages, so one of a few KiB could lie
/// in the page where the next begins, and the HAL (it takes the nearest buffer that holds an
/// address) would bind the short one for both. (The simulator's have no pages: its tests go lower.)
pub var least: usize = 1 << 20;

/// Whether m can be read in place: int8 rows inside a mapped file (not rows built on the heap), from
/// a multiple of 16 bytes on (the matvecs load that much at once).
pub fn fits(m: Mat) bool {
    if (comptime !hal.metal) return false;
    return m.enc == .q8r64 and m.data.len >= least and @intFromPtr(m.data.ptr) % 16 == 0 and @import("../../../operating_systems/guard.zig").lookupAddr(@intFromPtr(m.data.ptr)) != null;
}

test "a package's int8 rows are read where they are mapped, neighbours in launches of their own" {
    if (comptime !hal.metal) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const guard = @import("../../../operating_systems/guard.zig");
    const gpu = @import("../gpu.zig").Gpu.init(gpa, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    // two matrices back to back, as a package may store them, and one that is on the heap only
    const cols = 512;
    const rb = @import("../cpu/mat.zig").q8RowBytes(cols);
    const rows = 2048; // just over 1 MiB each
    const file = try gpa.alignedAlloc(u8, .fromByteUnits(16384), 2 * rows * rb + 16);
    defer gpa.free(file);
    var prng = std.Random.DefaultPrng.init(3);
    const r = prng.random();
    @memset(file, 0);
    for (0..2 * rows) |i| {
        for (file[i * rb ..][0..cols]) |*b| b.* = @bitCast(r.intRangeAtMost(i8, -127, 127));
        for (0..cols / 64) |g| std.mem.writeInt(u16, file[i * rb + cols + 2 * g ..][0..2], @bitCast(@as(f16, 0.01)), .little);
    }
    const a: Mat = .{ .enc = .q8r64, .rows = rows, .cols = cols, .data = file[0 .. rows * rb] };
    const b: Mat = .{ .enc = .q8r64, .rows = rows, .cols = cols, .data = file[rows * rb ..][0 .. rows * rb] };
    try std.testing.expect(!fits(a));
    guard.noteMap(@intFromPtr(file.ptr), file.len, null, 0);
    defer guard.forgetMap(@intFromPtr(file.ptr), file.len);
    try std.testing.expect(fits(a) and fits(b));
    try std.testing.expect(!fits(a.rowsView(0, 16))); // a few KiB: copied
    try std.testing.expect(!fits(.{ .enc = .q8r64, .rows = rows, .cols = cols, .data = file[8..][0 .. rows * rb] })); // not at 16 bytes
    try gpu.uploadQ8(a);
    try gpu.uploadQ8(b);
    try std.testing.expectEqual(@intFromPtr(a.data.ptr), gpu.find(a).?);
    try std.testing.expectEqual(@intFromPtr(b.data.ptr), gpu.find(b).?);
    try std.testing.expectEqual(@as(usize, 0), gpu.lendable(a));
    // one launch over both would read past the first one's buffer
    var x: [cols]f32 = undefined;
    for (&x) |*v| v.* = @floatFromInt(r.intRangeAtMost(i8, -127, 127)); // (whole: int8 inputs lose little)
    const dx = try gpu.allocF32(cols);
    defer gpu.freeDev(dx);
    const dy = try gpu.allocF32(2 * rows);
    defer gpu.freeDev(dy);
    try gpu.put(dx, &x);
    try gpu.mvDevMany(&.{ a, b }, dx, dy);
    var y: [2 * rows]f32 = undefined;
    try gpu.get(&y, dy);
    for (0..2 * rows) |i| {
        var row: [cols]f32 = undefined;
        (if (i < rows) a else b).row(i % rows, &row);
        var want: f32 = 0;
        for (row, x) |w, v| want += w * v;
        // the GPU's x is int8 with a scale a 64: half a step off at most, times weights up to 1.27
        try std.testing.expectApproxEqAbs(want, y[i], 60);
    }
    gpu.drop(a);
    try std.testing.expect(gpu.find(a) == null and gpu.find(b) != null);
}
