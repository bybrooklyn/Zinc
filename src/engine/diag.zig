const std = @import("std");

threadlocal var buf: [256]u8 = undefined;

/// Why the last load failed (which tensor / config key), for the CLI to print.
/// Control bytes are shown as '?': names in it come from files and could carry
/// terminal escapes or a newline that forges a log line.
pub threadlocal var last: []const u8 = "";

pub fn set(comptime fmt: []const u8, args: anytype) void {
    const n = if (std.fmt.bufPrint(&buf, fmt, args)) |s| s.len else |_| buf.len; // too long: the buffer, cut
    plain(buf[0..n]);
    last = buf[0..n];
}

/// Control bytes (below 0x20, 0x7f) of `s` become '?', in place.
pub fn plain(s: []u8) void {
    for (s) |*c| if (c.* < 0x20 or c.* == 0x7f) {
        c.* = '?';
    };
}

test "diag text carries no control bytes" {
    set("bad layer type '{s}'", .{"a\x1b[31m\nzn serve: listening"});
    try std.testing.expect(std.mem.indexOfAny(u8, last, "\x1b\n") == null);
    try std.testing.expect(std.mem.startsWith(u8, last, "bad layer type 'a?[31m?zn serve"));
}

test "diag set keeps the last message and truncates overlong ones to the buffer" {
    set("", .{});
    try std.testing.expectEqualSlices(u8, "", last);
    set("{s}:{d}", .{ "x", 42 });
    try std.testing.expectEqualSlices(u8, "x:42", last);
    // longer than the 256-byte buffer: bufPrint fails and last is the whole buffer
    const big = try std.testing.allocator.alloc(u8, 300);
    defer std.testing.allocator.free(big);
    @memset(big, 'a');
    set("{s}", .{big});
    try std.testing.expectEqual(@as(usize, 256), last.len);
    try std.testing.expectEqual(@as(u8, 'a'), last[255]);
}
