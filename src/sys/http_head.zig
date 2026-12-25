//! The headers of an answer that std's client read. std's own iterator takes for granted that a head
//! ends with an empty line, but std's reader also ends one at "\n\n", and too early after a line of
//! one letter: there the iterator reads on behind the head. So any server could end the program.
const std = @import("std");

pub const Headers = struct {
    lines: std.mem.SplitIterator(u8, .sequence),

    pub fn next(h: *Headers) ?std.http.Header {
        const l = std.mem.trimEnd(u8, h.lines.next() orelse return null, "\n");
        const colon = std.mem.indexOfScalar(u8, l, ':') orelse return if (l.len == 0) null else .{ .name = l, .value = "" };
        return .{ .name = l[0..colon], .value = std.mem.trim(u8, l[colon + 1 ..], " \t") };
    }
};

/// Of a head as std has it: `resp.head.bytes`.
pub fn of(bytes: []const u8) Headers {
    var it = std.mem.splitSequence(u8, bytes, "\r\n");
    _ = it.first(); // the status
    return .{ .lines = it };
}

test "http head: each header, however the head ends" {
    for ([_][]const u8{ "HTTP/1.1 200 OK\r\nA: b\r\nc:d:e \r\nx\r\n\r\n", "HTTP/1.1 200 OK\r\nA: b\r\nc:d:e \r\nx\n\n", "HTTP/1.1 200 OK\r\nA: b\r\nc:d:e \r\nx\r\n" }) |s| {
        var it = of(s);
        for ([_][2][]const u8{ .{ "A", "b" }, .{ "c", "d:e" }, .{ "x", "" } }) |w| {
            const h = it.next().?;
            try std.testing.expectEqualStrings(w[0], h.name);
            try std.testing.expectEqualStrings(w[1], h.value);
        }
        try std.testing.expect(it.next() == null);
    }
    for ([_][]const u8{ "", "\n\n", "HTTP/1.1 200 OK\n\n", "HTTP/1.1 200 OK\r\n\r\n" }) |s| {
        var it = of(s);
        try std.testing.expect(it.next() == null);
    }
}
