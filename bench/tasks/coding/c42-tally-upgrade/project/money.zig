const std = @import("std");

pub const Money = struct {
    cents: i64,

    pub fn format(self: Money, comptime fmt: []const u8, options: std.fmt.FormatOptions, writer: anytype) !void {
        _ = fmt;
        _ = options;
        const a = std.math.absCast(self.cents);
        const sign: []const u8 = if (self.cents < 0) "-" else "";
        try writer.print("{s}{d}.{d:0>2}", .{ sign, a / 100, a % 100 });
    }
};
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
