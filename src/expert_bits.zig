//! `zig build expert-bits`: see model_files/quantization/measuring/expert_bits.zig.
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    try @import("zinc").expert_bits.main(init);
}
