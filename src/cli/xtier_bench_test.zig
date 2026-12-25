const std = @import("std");
const testing = std.testing;
const b = @import("xtier_bench.zig");

test "bench xtier rejects no source" {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try testing.expectEqual(@as(u8, 2), try b.run(testing.io, testing.allocator, &.{}, &w));
}

test "bench xtier: bad values are usage, an unknown flag is named" {
    const cases = [_]struct { args: []const []const u8, code: u8 }{
        .{ .args = &.{ "--bogus", "x" }, .code = 1 },
        .{ .args = &.{ "--help", "x" }, .code = 0 },
        .{ .args = &.{"--trace"}, .code = 2 },
        .{ .args = &.{ "--gen", "--tokens", "abc" }, .code = 2 },
        .{ .args = &.{ "--gen", "--seed", "-1" }, .code = 2 },
        .{ .args = &.{ "--gen", "--vram-free", "junk" }, .code = 2 },
        .{ .args = &.{ "--gen", "--ram-free", "junk" }, .code = 2 },
        .{ .args = &.{ "--gen", "--ram", "junk" }, .code = 2 },
        .{ .args = &.{ "--gen", "--recall", "abc" }, .code = 2 },
        .{ .args = &.{ "--gen", "--xbytes", "x" }, .code = 2 },
    };
    for (cases) |c| {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try testing.expectEqual(c.code, try b.run(testing.io, testing.allocator, c.args, &out.writer));
        try testing.expect(std.mem.indexOf(u8, out.written(), "usage: zn bench xtier") != null);
    }
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectEqual(@as(u8, 1), try b.run(testing.io, testing.allocator, &.{ "--bogus", "x" }, &out.writer));
    try testing.expect(std.mem.indexOf(u8, out.written(), "unknown flag '--bogus'") != null);
}

test "bench xtier --gen: a small synthetic trace replays" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectEqual(@as(u8, 0), try b.run(testing.io, testing.allocator, &.{ "--gen", "--tokens", "24", "--seed", "7" }, &out.writer));
    try testing.expect(std.mem.indexOf(u8, out.written(), "three tiers") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "replay:") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "prefetch (modelled") != null);
}
