//! Writes src/engine/hardware/nvidia/kernels/ptx.sums (ptx_sums.zig there); the last step of `zig build ptx`.
const std = @import("std");
const sums = @import("ptx_sums");

pub fn main(init: std.process.Init) !void {
    var dir = try std.Io.Dir.cwd().openDir(init.io, sums.dir_path, .{});
    defer dir.close(init.io);
    try dir.writeFile(init.io, .{ .sub_path = sums.file_name, .data = try sums.render(init.io, init.arena.allocator(), dir) });
}
