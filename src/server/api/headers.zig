//! A request's first lines, read.
const std = @import("std");
pub const chat = @import("../../engine/tokenizer/chat.zig");
const routes_zig = @import("routes.zig");
pub const chatApi = routes_zig.chatApi;

/// Whether the header block has a header called `name` (any case).
pub fn hasHeader(req_hdrs: []const u8, name: []const u8) bool {
    @setRuntimeSafety(true);
    var lines = std.mem.splitSequence(u8, req_hdrs, "\r\n");
    _ = lines.next(); // request line
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " \t"), name)) return true;
    }
    return false;
}

/// The trimmed value of header `name`, or null when absent.
pub fn headerValue(req_hdrs: []const u8, name: []const u8) ?[]const u8 {
    @setRuntimeSafety(true);
    var lines = std.mem.splitSequence(u8, req_hdrs, "\r\n");
    _ = lines.next();
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " \t"), name)) continue;
        return std.mem.trim(u8, line[colon + 1 ..], " \t");
    }
    return null;
}

/// Whether header `name` carries `value` (any case, trimmed).
pub fn headerValueIs(req_hdrs: []const u8, name: []const u8, value: []const u8) bool {
    @setRuntimeSafety(true);
    var lines = std.mem.splitSequence(u8, req_hdrs, "\r\n");
    _ = lines.next();
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " \t"), name)) continue;
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[colon + 1 ..], " \t"), value)) return true;
    }
    return false;
}

/// Content-Length (0 when absent). Digits only; repeats must agree; too big for usize
/// is TooLarge.
pub fn parseContentLength(req_hdrs: []const u8) error{ BadLength, TooLarge }!usize {
    @setRuntimeSafety(true);
    var found: ?usize = null;
    var lines = std.mem.splitSequence(u8, req_hdrs, "\r\n");
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " \t"), "Content-Length")) continue;
        const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (val.len == 0) return error.BadLength;
        for (val) |ch| if (!std.ascii.isDigit(ch)) return error.BadLength;
        const n = std.fmt.parseInt(usize, val, 10) catch return error.TooLarge;
        if (found != null and found.? != n) return error.BadLength;
        found = n;
    }
    return found orelse 0;
}

/// The body's top-level "stream" is true (not a "stream" key inside messages or tools).
pub fn wantsStream(alloc: std.mem.Allocator, req: []const u8) bool {
    @setRuntimeSafety(true);
    const at = std.mem.indexOf(u8, req, "\r\n\r\n") orelse return false;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, req[at + 4 ..], .{}) catch return false;
    defer parsed.deinit();
    return streamOf(parsed.value);
}

/// wantsStream of a body parsed already.
pub fn streamOf(root: ?std.json.Value) bool {
    const r = root orelse return false;
    if (r != .object) return false;
    const v = r.object.get("stream") orelse return false;
    return v == .bool and v.bool;
}

test "wantsStream reads the top-level stream field only" {
    const a = std.testing.allocator;
    const head = "POST /v1/messages HTTP/1.1\r\nHost: localhost\r\n\r\n";
    try std.testing.expect(wantsStream(a, head ++ "{\"stream\" : true,\"messages\":[]}"));
    try std.testing.expect(!wantsStream(a, head ++ "{\"stream\":false,\"messages\":[{\"role\":\"assistant\",\"content\":[{\"type\":\"tool_use\",\"id\":\"t\",\"name\":\"x\",\"input\":{\"stream\":true}}]}]}"));
    try std.testing.expect(!wantsStream(a, head ++ "{\"messages\":[]}"));
    try std.testing.expect(!wantsStream(a, head ++ "not json \"stream\":true"));
}

test "parseContentLength: absent, empty, agreeing repeats, overflow is distinct" {
    try std.testing.expectEqual(@as(usize, 0), try parseContentLength("GET / HTTP/1.1\r\nHost: x\r\n\r\n"));
    try std.testing.expectEqual(@as(usize, 0), try parseContentLength(""));
    try std.testing.expectEqual(@as(usize, 5), try parseContentLength("POST / HTTP/1.1\r\nContent-Length: 0005")); // leading zeros, no trailing CRLF
    try std.testing.expectEqual(@as(usize, 42), try parseContentLength("POST / HTTP/1.1\r\ncontent-length:\t 42 \t\r\n\r\n"));
    try std.testing.expectEqual(@as(usize, 5), try parseContentLength("POST / HTTP/1.1\r\nContent-Length: 5\r\nContent-Length: 05\r\n\r\n")); // repeats that numerically agree
    try std.testing.expectEqual(@as(usize, 0), try parseContentLength("POST / HTTP/1.1\r\nX: Content-Length: 9\r\n\r\n")); // first colon ends the name
    for ([_][]const u8{ "Content-Length:\r\n", "Content-Length:  \t\r\n", "Content-Length: -1\r\n", "Content-Length: 1.0\r\n", "Content-Length: 1 0\r\n", "Content-Length: 5x\r\n" }) |h| {
        const req = try std.mem.concat(std.testing.allocator, u8, &.{ "POST / HTTP/1.1\r\n", h, "\r\n" });
        defer std.testing.allocator.free(req);
        try std.testing.expectError(error.BadLength, parseContentLength(req));
    }
    try std.testing.expectError(error.BadLength, parseContentLength("POST / HTTP/1.1\r\nContent-Length: 5\r\nContent-Length: 6\r\n\r\n"));
    try std.testing.expectError(error.TooLarge, parseContentLength("POST / HTTP/1.1\r\nContent-Length: 99999999999999999999999\r\n\r\n"));
    var buf: [32]u8 = undefined;
    const max = try std.fmt.bufPrint(&buf, "{d}", .{std.math.maxInt(usize)});
    const max_req = try std.mem.concat(std.testing.allocator, u8, &.{ "POST / HTTP/1.1\r\nContent-Length: ", max, "\r\n\r\n" });
    defer std.testing.allocator.free(max_req);
    try std.testing.expectEqual(std.math.maxInt(usize), try parseContentLength(max_req));
}

pub fn requestTarget(req: []const u8) []const u8 {
    const line = std.mem.sliceTo(req, '\r');
    const method = std.mem.cutScalar(u8, line, ' ') orelse return "";
    return std.mem.sliceTo(method[1], ' ');
}

pub fn requestPath(req: []const u8) []const u8 {
    return std.mem.sliceTo(requestTarget(req), '?');
}

pub fn getRoute(req: []const u8, path: []const u8) bool {
    return std.mem.startsWith(u8, req, "GET ") and std.mem.eql(u8, requestPath(req), path);
}

test "routes accept a query string" {
    try std.testing.expectEqual(chat.Api.anthropic, chatApi("POST /v1/messages?beta=true HTTP/1.1").?);
    try std.testing.expectEqual(chat.Api.openai, chatApi("POST /v1/chat/completions HTTP/1.1").?);
    try std.testing.expectEqual(@as(?chat.Api, null), chatApi("POST /v1/messagesx HTTP/1.1"));
}
