//! How deep and how large a request's JSON may be.
const std = @import("std");
const http = @import("../http.zig");
const http_bounds_test = @import("../http_bounds_test.zig");
const requestPath = http.requestPath;
const expectConnection = http_bounds_test.expectConnection;

/// The most JSON values a body may hold: a parse costs ~50 B a value in a release build
/// (~185 B in Debug), however small the value. Long chats hold a few thousand; an export
/// keeps its token ids, so an import may hold more.
pub fn maxValues(req: []const u8) usize {
    return if (std.mem.eql(u8, requestPath(req), "/zinc/conversations/import")) 1 << 21 else 1 << 18;
}

/// What a body would cost parsed, by one scan: nested past 256 (parsing is iterative, but
/// writing a Value out or copying one recurses: 4M levels of "[" overflowed a thread's
/// stack in Stringify), or more than `max` values (counted as `[`, `{` and `,` outside
/// strings).
pub fn jsonShape(body: []const u8, max: usize) enum { ok, deep, many } {
    @setRuntimeSafety(true);
    var depth: usize = 0;
    var values: usize = 0;
    var in_str = false;
    var esc = false;
    for (body) |c| {
        if (in_str) {
            if (esc) esc = false else if (c == '\\') esc = true else if (c == '"') in_str = false;
            continue;
        }
        switch (c) {
            '"' => in_str = true,
            '[', '{' => {
                depth += 1;
                values += 1;
                if (depth > 256) return .deep;
            },
            ',' => values += 1,
            ']', '}' => depth -|= 1,
            else => {},
        }
        if (values > max) return .many;
    }
    return .ok;
}

fn tooDeep(body: []const u8) bool {
    return jsonShape(body, std.math.maxInt(usize)) == .deep;
}

test "a JSON body nested past 256 levels is a 400, not a stack overflow" {
    const open: [300]u8 = @splat('[');
    const close: [300]u8 = @splat(']');
    const deep = open ++ close;
    try expectConnection(.{}, std.fmt.comptimePrint("POST /tokenize HTTP/1.1\r\nHost: localhost\r\nContent-Length: {d}\r\n\r\n", .{deep.len}) ++ deep, "400");
    try std.testing.expect(!tooDeep("{\"a\":\"" ++ open ++ "\\\"\"}"));
    try std.testing.expect(!tooDeep(open[0..256] ++ close[0..256]));
}

test "jsonShape: the value budget, string escapes, unbalanced closers; maxValues import allowance" {
    try std.testing.expectEqual(.ok, jsonShape("", 0));
    try std.testing.expectEqual(.ok, jsonShape("[1,2,3]", 3)); // 1 opener + 2 commas
    try std.testing.expectEqual(.many, jsonShape("[1,2,3]", 2));
    try std.testing.expectEqual(.ok, jsonShape("{\"a\":1,\"b\":2}", 2));
    try std.testing.expectEqual(.many, jsonShape("{\"a\":1,\"b\":2}", 1));
    try std.testing.expectEqual(.ok, jsonShape("\"[,,{{\"", 0)); // brackets/commas in a string cost nothing
    try std.testing.expectEqual(.ok, jsonShape("\"a\\\"[[[\"", 0)); // an escaped quote does not end the string
    try std.testing.expectEqual(.many, jsonShape("\"a\\\\\"[", 0)); // an escaped backslash does: the quote ends it, [ counts
    try std.testing.expectEqual(.ok, jsonShape("]]]}}", 0)); // closers saturate at depth 0, never deep
    try std.testing.expectEqual(.ok, jsonShape("\"[[[", 0)); // unterminated string: still inside it
    const open257: [257]u8 = @splat('[');
    try std.testing.expectEqual(.deep, jsonShape(&open257, std.math.maxInt(usize)));
    try std.testing.expectEqual(@as(usize, 1 << 18), maxValues("POST /tokenize HTTP/1.1\r\n\r\n"));
    try std.testing.expectEqual(@as(usize, 1 << 21), maxValues("POST /zinc/conversations/import HTTP/1.1\r\n\r\n"));
    try std.testing.expectEqual(@as(usize, 1 << 21), maxValues("POST /zinc/conversations/import?x=1 HTTP/1.1\r\n\r\n"));
    try std.testing.expectEqual(@as(usize, 1 << 18), maxValues("POST /zinc/conversations/importx HTTP/1.1\r\n\r\n"));
}
