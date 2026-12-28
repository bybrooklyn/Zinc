//! `zig build tcqlo-quant`: see engine/tcqlo_quant.zig.
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    try @import("zinc").tcqlo_quant.main(init);
}
