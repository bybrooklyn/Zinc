//! Fuzz: any call, cut anywhere, is shown without a crash and as JSON.
const std = @import("std");
const fuzz = @import("../tests/broken_input/fuzz.zig");
const live = @import("live_call.zig");
const view = @import("live_call_test.zig");
const tool = @import("../agent_tools/tool.zig");

const words = [_][]const u8{ "<function=write_file>", "<function=", "<parameter=content>", "<parameter=path>", "<parameter=", "</parameter>", "</function>", "\n", "\r\n", ">", "<", "{", "\"", "\u{e9}", "\u{1f600}", "\xff", "\xc3" };
const seeds = [_][]const u8{
    "<function=write_file>\n<parameter=path>\na.rs\n</parameter>\n<parameter=content>\nfn main() {}\n</parameter>\n</function>",
    "\n<function=write_file><parameter=content>x</parameter></function>",
};

fn one(_: void, gpa: std.mem.Allocator, in: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var reg: tool.Registry = .{ .gpa = gpa };
    defer reg.deinit();
    try view.registry(&reg);
    var got: view.Got = .{ .a = a };
    var w: live.Writing = .{ .a = a, .sink = got.sink(), .reg = &reg };
    var rng = std.Random.DefaultPrng.init(std.hash.Wyhash.hash(0, in));
    var n: usize = 0;
    while (n < in.len) {
        n = @min(in.len, n + rng.random().intRangeAtMost(usize, 1, 7));
        try w.feed(in[0..n]);
    }
    _ = try w.done(in);
}

test "fuzz: a call shown while it is written" {
    try fuzz.run("live_call", &seeds, .{ .words = &words }, {}, one);
}
