//! JSON-RPC 2.0 pieces shared by the MCP transports.
const std = @import("std");
const deep = @import("../../server/api/formats/json_deep.zig");

pub const KV = struct { name: []const u8, value: []const u8 };

pub fn now(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Clock.awake.now(io).nanoseconds, std.time.ns_per_ms));
}

/// What to do with one incoming message while waiting for response `want`.
pub const Action = union(enum) {
    ours, // the response to `want`
    reply: []u8, // a server request: send this back (owned)
    changed, // the server says that its tools are others now
    skip, // a notification, a stale response or garbage
};

pub fn handle(a: std.mem.Allocator, msg: []const u8, want: u64) !Action {
    if (deep.tooDeep(msg)) return error.BadResponse; // parts of it are written again, and std's writer ends the program there
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), msg, .{}) catch return .skip;
    if (v != .object) return .skip;
    const o = v.object;
    const method = o.get("method");
    const id = o.get("id") orelse return if (method != null and method.? == .string and std.mem.eql(u8, method.?.string, "notifications/tools/list_changed")) .changed else .skip;
    if (method) |m| {
        const ping = m == .string and std.mem.eql(u8, m.string, "ping");
        return .{ .reply = try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{f},{s}}}", .{
            std.json.fmt(id, .{}),
            if (ping) "\"result\":{}" else "\"error\":{\"code\":-32601,\"message\":\"method not found\"}",
        }) };
    }
    if (id == .integer and id.integer == want) return .ours;
    return .skip;
}

test "handle: ours, stale, ping, other requests, notifications" {
    const a = std.testing.allocator;
    try std.testing.expect(try handle(a, "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{}}", 3) == .ours);
    try std.testing.expect(try handle(a, "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{}}", 3) == .skip);
    try std.testing.expect(try handle(a, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/x\"}", 3) == .skip);
    try std.testing.expect(try handle(a, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\"}", 3) == .changed);
    try std.testing.expect(try handle(a, "not json", 3) == .skip);
    const p = try handle(a, "{\"jsonrpc\":\"2.0\",\"id\":\"s1\",\"method\":\"ping\"}", 3);
    defer a.free(p.reply);
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":\"s1\",\"result\":{}}", p.reply);
    const r = try handle(a, "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"roots/list\"}", 3);
    defer a.free(r.reply);
    try std.testing.expect(std.mem.indexOf(u8, r.reply, "-32601") != null);
}

test "an MCP message nested deeper than anybody means it is refused: std's writer ends the program at it" {
    const gpa = std.testing.allocator;
    const open: [200_000]u8 = @splat('[');
    const close: [200_000]u8 = @splat(']');
    const Say = struct { []const u8, []const u8 };
    for ([_]Say{ .{ "{\"id\":", ",\"method\":\"ping\"}" }, .{ "{\"id\":1,\"result\":{\"tools\":", "}}" } }) |x| {
        const m = try std.mem.concat(gpa, u8, &.{ x[0], &open, &close, x[1] });
        defer gpa.free(m);
        try std.testing.expectError(error.BadResponse, handle(gpa, m, 1));
    }
}
