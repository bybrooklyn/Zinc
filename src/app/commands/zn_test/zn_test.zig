//! `zn test`: what Zinc does on this computer, measured.
const std = @import("std");
const speed = @import("speed.zig");

const usage =
    \\usage: zn test speed [-- SERVE OPTIONS]
    \\  Starts Zinc, asks 40 questions, one about a file and one in a long chat, and shows how
    \\  fast it answers and how many answers are right, beside the last run on this computer.
    \\  After --: options for zn serve, to test another model (-- --model DIR --experts FILE).
    \\
;

pub fn run(io: std.Io, gpa: std.mem.Allocator, args: []const []const u8, out: *std.Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    if (args.len == 1 and std.mem.eql(u8, args[0], "--help")) {
        try out.writeAll(usage);
        try out.flush();
        return 0;
    }
    if (args.len == 0 or !std.mem.eql(u8, args[0], "speed")) return @import("../cli_io.zig").badFlag(out, "test", if (args.len == 0) "" else args[0], usage);
    if (args.len > 1 and !std.mem.eql(u8, args[1], "--")) return @import("../cli_io.zig").badFlag(out, "test speed", args[1], usage);
    return speed.run(io, arena.allocator(), if (args.len > 1) args[2..] else &.{}, out);
}

test {
    _ = speed;
    _ = @import("grade.zig");
}
