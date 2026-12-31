//! Fuzz target for .qpk files: header, index, tensors.
const std = @import("std");
const fuzz = @import("../../tests/broken_input/fuzz.zig");
const qpk = @import("qpk.zig");

fn one(_: void, a: std.mem.Allocator, in: []const u8) !void {
    for ([_]bool{ false, true }) |verify| {
        var p = try qpk.openMem(a, in, verify);
        defer p.deinit();
        for (p.tensors, 0..) |*t, i| {
            _ = t.nameSlice();
            const d = p.tensorData(i) orelse continue;
            if (@intFromPtr(d.ptr) < @intFromPtr(in.ptr) or @intFromPtr(d.ptr) + d.len > @intFromPtr(in.ptr) + in.len) return error.Invariant;
        }
        if (p.tensorData(p.tensors.len) != null) return error.Invariant;
    }
}

test "fuzz: qpk files" {
    const a = std.testing.allocator;
    const T = qpk.WriteTensor;
    const small = try qpk.writeMem(a, @splat(9), @splat(8), 7, &.{
        T{ .name = "a", .layout = .nibble4, .bits = 4, .scale_dtype = .fp16, .group_size = 64, .rows = 2, .cols = 64, .data = "0123456789" },
        T{ .name = "b.c", .layout = .nibble4, .bits = 2, .scale_dtype = .fp16, .group_size = 64, .rows = 1, .cols = 64, .data = "xyz" },
    });
    defer a.free(small);
    try fuzz.run("qpk", &.{small}, .{ .iters = 1000 }, {}, one);
}
