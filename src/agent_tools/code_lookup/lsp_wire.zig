//! The language server protocol on the wire: a head with the length, then JSON. And file: addresses.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const max_body = 32 << 20;

/// `body` with its head, ready to send.
pub fn frame(a: Allocator, body: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "Content-Length: {d}\r\n\r\n{s}", .{ body.len, body });
}

/// Takes the bytes as they come and gives whole messages.
pub const Reader = struct {
    gpa: Allocator,
    buf: std.ArrayList(u8) = .empty,
    at: usize = 0, // up to here it has been given

    pub fn deinit(r: *Reader) void {
        r.buf.deinit(r.gpa);
    }

    pub fn add(r: *Reader, bytes: []const u8) !void {
        if (r.at > 0) {
            std.mem.copyForwards(u8, r.buf.items, r.buf.items[r.at..]);
            r.buf.shrinkRetainingCapacity(r.buf.items.len - r.at);
            r.at = 0;
        }
        if (r.buf.items.len + bytes.len > max_body + 4096) return error.TooLarge;
        try r.buf.appendSlice(r.gpa, bytes);
    }

    /// The next message; it stands until the next `add`. Null: it is not whole yet.
    pub fn next(r: *Reader) !?[]const u8 {
        const s = r.buf.items[r.at..];
        const end = std.mem.indexOf(u8, s, "\r\n\r\n") orelse return if (s.len > 4096) error.NotLsp else null;
        var it = std.mem.splitSequence(u8, s[0..end], "\r\n");
        const n = while (it.next()) |l| {
            const c = std.mem.indexOfScalar(u8, l, ':') orelse return error.NotLsp;
            if (!std.ascii.eqlIgnoreCase(l[0..c], "content-length")) continue;
            break std.fmt.parseInt(usize, std.mem.trim(u8, l[c + 1 ..], " "), 10) catch return error.NotLsp;
        } else return error.NotLsp;
        if (n > max_body) return error.TooLarge;
        if (s.len - end - 4 < n) return null;
        r.at += end + 4 + n;
        return s[end + 4 ..][0..n];
    }
};

/// file:///home/me/a%20b.c
pub fn uri(a: Allocator, p: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "file://");
    for (p) |c| if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "/-._~", c) != null) try out.append(a, c) else try out.print(a, "%{X:0>2}", .{c});
    return out.items;
}

/// The path in such an address; null: it is of another kind.
pub fn path(a: Allocator, s: []const u8) !?[]const u8 {
    if (!std.mem.startsWith(u8, s, "file:///")) return null;
    const p = s[7..];
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < p.len) : (i += 1) if (p[i] == '%' and i + 2 < p.len) {
        try out.append(a, std.fmt.parseInt(u8, p[i + 1 ..][0..2], 16) catch return null);
        i += 2;
    } else try out.append(a, p[i]);
    return if (std.mem.indexOfScalar(u8, out.items, 0) == null) out.items else null;
}

test "lsp wire: messages come whole however they are cut, and what is none ends it" {
    const gpa = std.testing.allocator;
    const m = "Content-Length: 7\r\nContent-Type: x\r\n\r\n{\"a\":1}content-length:2\r\n\r\n{}Content-Length: 5\r\n\r\n[1,";
    for ([_]usize{ 1, 2, 7, 40, m.len }) |step| {
        var r: Reader = .{ .gpa = gpa };
        defer r.deinit();
        var got: std.ArrayList(u8) = .empty;
        defer got.deinit(gpa);
        var i: usize = 0;
        while (i < m.len) : (i += step) {
            try r.add(m[i..@min(i + step, m.len)]);
            while (try r.next()) |x| try got.print(gpa, "{s};", .{x});
        }
        try std.testing.expectEqualStrings("{\"a\":1};{};", got.items);
    }
    for ([_][]const u8{ "hello\r\n\r\n", "Content-Length: x\r\n\r\n", "X: 1\r\n\r\n", &@as([5000]u8, @splat('x')) }) |s| {
        var r: Reader = .{ .gpa = gpa };
        defer r.deinit();
        try r.add(s);
        try std.testing.expectError(error.NotLsp, r.next());
    }
    var r: Reader = .{ .gpa = gpa };
    defer r.deinit();
    try r.add("Content-Length: 99999999999\r\n\r\n");
    try std.testing.expectError(error.TooLarge, r.next());
}

test "lsp wire: a path and its address" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const p = "/home/me/a b/\xc3\xa4#%.c";
    try std.testing.expectEqualStrings("file:///home/me/a%20b/%C3%A4%23%25.c", try uri(a, p));
    try std.testing.expectEqualStrings(p, (try path(a, try uri(a, p))).?);
    for ([_][]const u8{ "untitled:x", "file://host/x", "file:///a%00b", "file:///a%zz" }) |x| try std.testing.expect(try path(a, x) == null);
}
