//! The head of an HTTP request to the MCP server, and whether it may come in. A request needs
//! the key wherever it comes from, this computer too: any program or web page can reach a port.
//! Pages of other sites are kept out by Origin, and by Host, which a rebound name gives away.
const std = @import("std");
const access = @import("../../server/access/access.zig");
const wire = @import("wire.zig");
const eqlName = std.ascii.eqlIgnoreCase;

pub const Head = struct {
    method: []const u8,
    path: []const u8,
    text: []const u8, // all of it

    pub fn read(text: []const u8) ?Head {
        var it = std.mem.splitScalar(u8, std.mem.sliceTo(text, '\r'), ' ');
        const method = it.next() orelse return null;
        const target = it.next() orelse return null;
        if (!std.mem.startsWith(u8, it.next() orelse return null, "HTTP/1.") or it.next() != null) return null;
        return .{ .method = method, .path = target[0 .. std.mem.indexOfScalar(u8, target, '?') orelse target.len], .text = text };
    }

    /// Its value; null also when it is there twice: whose word would count?
    pub fn get(h: *const Head, name: []const u8) ?[]const u8 {
        var found: ?[]const u8 = null;
        var it = std.mem.splitSequence(u8, h.text, "\r\n");
        _ = it.next();
        while (it.next()) |l| {
            const colon = std.mem.indexOfScalar(u8, l, ':') orelse continue;
            if (!eqlName(l[0..colon], name)) continue;
            if (found != null) return null;
            found = std.mem.trim(u8, l[colon + 1 ..], " \t");
        }
        return found;
    }

    pub fn has(h: *const Head, name: []const u8) bool {
        var it = std.mem.splitSequence(u8, h.text, "\r\n");
        _ = it.next();
        while (it.next()) |l| if (std.mem.indexOfScalar(u8, l, ':')) |c| if (eqlName(std.mem.trim(u8, l[0..c], " \t"), name)) return true;
        return false;
    }

    /// Where it comes from: this computer or the tailnet, by its own names, and by no page of
    /// another site. One a proxy passed on counts as from anywhere.
    pub fn near(h: *const Head, peer: access.Peer) bool {
        if (access.effective(peer, h.text) == .other) return false;
        const host = h.get("Host") orelse return false;
        if (!access.hostOk(peer, host)) return false;
        if (!h.has("Origin")) return true;
        const o = h.get("Origin") orelse return false;
        return std.mem.startsWith(u8, o, "http://") and eqlName(o[7..], host);
    }

    pub fn key(h: *const Head) ?[]const u8 {
        const v = h.get("Authorization") orelse return null;
        return if (v.len > 7 and eqlName(v[0..7], "Bearer ")) std.mem.trim(u8, v[7..], " \t") else null;
    }

    /// Its body's length. Null: it does not say, or not clearly.
    pub fn length(h: *const Head) ?usize {
        if (h.has("Transfer-Encoding")) return null;
        const v = h.get("Content-Length") orelse return null;
        for (v) |c| if (!std.ascii.isDigit(c)) return null;
        return std.fmt.parseInt(usize, v, 10) catch null;
    }

    /// Whether it speaks a version that knows no `_meta` one: then the header alone says which.
    pub fn greeting(h: *const Head) bool {
        const v = h.get("MCP-Protocol-Version") orelse return !h.has("MCP-Protocol-Version");
        for (wire.greeted) |x| if (std.mem.eql(u8, x, v)) return true;
        return false;
    }

    /// The headers of the new revision have to say what the body says. Null: they do.
    pub fn differs(h: *const Head, a: std.mem.Allocator, r: *const wire.Request) !?[]const u8 {
        if (r.era != .modern) return null;
        if (!is(h.get("MCP-Protocol-Version"), r.version)) return "Header mismatch: MCP-Protocol-Version is missing or not the body's";
        if (!is(h.get("Mcp-Method"), r.method)) return "Header mismatch: Mcp-Method is missing or not the body's";
        if (std.mem.eql(u8, r.method, "tools/call") and !is(try plain(a, h.get("Mcp-Name")), r.name())) return "Header mismatch: Mcp-Name is missing or not the body's";
        return null;
    }

    fn is(x: ?[]const u8, y: []const u8) bool {
        return if (x) |s| std.mem.eql(u8, s, y) else false;
    }
};

/// A header's value may come as =?base64?...?=.
fn plain(a: std.mem.Allocator, v: ?[]const u8) !?[]const u8 {
    const s = v orelse return null;
    if (!std.mem.startsWith(u8, s, "=?base64?") or !std.mem.endsWith(u8, s, "?=") or s.len < 11) return s;
    const in = s[9 .. s.len - 2];
    const d = std.base64.standard.Decoder;
    const out = try a.alloc(u8, d.calcSizeForSlice(in) catch return null);
    d.decode(out, in) catch return null;
    return out;
}

test "mcp server: who may come in over the network, by the request's head" {
    access.test_addr = .{ 100, 64, 0, 9 };
    defer access.test_addr = null;
    const T = struct { access.Peer, []const u8, bool };
    for ([_]T{
        .{ .loopback, "Host: 127.0.0.1:8391", true },
        .{ .loopback, "Host: localhost:8391\r\nOrigin: http://localhost:8391", true },
        .{ .loopback, "Host: evil.example", false }, // a rebound name
        .{ .loopback, "Host: localhost:8391\r\nOrigin: https://evil.example", false },
        .{ .loopback, "Host: localhost:8391\r\nOrigin: http://localhost:3000", false },
        .{ .loopback, "Host: localhost:8391\r\nOrigin: null", false },
        .{ .loopback, "Host: localhost:8391\r\nOrigin: http://localhost:8391\r\nOrigin: http://localhost:8391", false },
        .{ .loopback, "Host: localhost\r\nHost: evil.example", false },
        .{ .loopback, "X: 1", false },
        .{ .loopback, "Host: localhost\r\nX-Forwarded-For: 1.2.3.4", false }, // through a proxy: from anywhere
        .{ .tailscale, "Host: 100.64.0.9:8391", true },
        .{ .tailscale, "Host: 100.64.0.8:8391", false },
        .{ .other, "Host: 100.64.0.9:8391", false },
    }) |t| {
        errdefer std.debug.print("{s}\n", .{t[1]});
        var b: [400]u8 = undefined;
        const h = Head.read(try std.fmt.bufPrint(&b, "POST /mcp HTTP/1.1\r\n{s}\r\n", .{t[1]})).?;
        try std.testing.expectEqual(t[2], h.near(t[0]));
    }
    for ([_][]const u8{ "", "GET", "GET /", "GET / HTTP/2\r\n", "a b c d\r\n", "\x00\xff\r\n" }) |s| try std.testing.expect(Head.read(s) == null);
}

test "mcp server: the key, the length and the headers of the new revision" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const h = Head.read("POST /mcp?x=1 HTTP/1.1\r\nauthorization: bearer  k1 \r\nContent-Length: 12\r\nMCP-Protocol-Version: 2026-07-28\r\nMcp-Method: tools/call\r\nMcp-Name: =?base64?dGFzaw==?=").?;
    try std.testing.expectEqualStrings("/mcp", h.path);
    try std.testing.expectEqualStrings("k1", h.key().?);
    try std.testing.expectEqual(@as(usize, 12), h.length().?);
    for ([_][]const u8{ "Content-Length: -1", "Content-Length: 1\r\nContent-Length: 2", "Content-Length: 5\r\nTransfer-Encoding: chunked", "X: y", "Content-Length: 99999999999999999999999" }) |s| try std.testing.expect(Head.read(try std.mem.concat(a, u8, &.{ "POST / HTTP/1.1\r\n", s })).?.length() == null);
    var r: wire.Request = .{ .id = .{ .integer = 1 }, .method = "tools/call", .era = .modern, .version = wire.modern };
    try r.params.put(a, "name", .{ .string = "task" });
    try std.testing.expect(try h.differs(a, &r) == null and !h.greeting());
    try r.params.put(a, "name", .{ .string = "look" });
    try std.testing.expect(try h.differs(a, &r) != null);
    r.method = "tools/list";
    try std.testing.expect(try h.differs(a, &r) != null);
    r.era = .greeting;
    try std.testing.expect(try h.differs(a, &r) == null);
    try std.testing.expect(Head.read("POST / HTTP/1.1\r\nMCP-Protocol-Version: 2025-06-18").?.greeting() and Head.read("POST / HTTP/1.1\r\nA: b").?.greeting());
}
