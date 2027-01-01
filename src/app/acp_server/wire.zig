//! ACP's messages (Agent Client Protocol, version 1, agentclientprotocol.com), without a
//! transport: JSON-RPC 2.0 read from one line and written as one line. The names and shapes
//! here are the protocol's; serve.zig and test.zig pin them, and docs/16-cli-and-config.md
//! says what Zinc makes of them.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Obj = std.json.ObjectMap;

/// A prompt can carry files; a message is still bounded, and nested far less than that.
pub const max_message = 16 << 20;
const max_depth = 64;

pub const Code = enum(i32) {
    parse = -32700,
    request = -32600,
    method = -32601,
    params = -32602,
    internal = -32603,
    busy = -32000, // in JSON-RPC's server-error range
};

pub const Request = struct {
    id: Value, // a string or a whole number
    method: []const u8,
    params: Obj = .empty,
};

pub const Fault = struct { id: ?Value = null, code: Code, text: []const u8 };

pub const Message = union(enum) {
    request: Request,
    notify: struct { method: []const u8, params: Obj = .empty },
    response: struct { id: Value, result: ?Value, faulted: bool },
    fault: Fault,
};

pub fn str(o: Obj, k: []const u8) ?[]const u8 {
    const v = o.get(k) orelse return null;
    return if (v == .string) v.string else null;
}

/// Brackets inside brackets cost far more memory than bytes: counted before anything is parsed.
fn tooDeep(s: []const u8) bool {
    var depth: usize = 0;
    var quoted = false;
    var i: usize = 0;
    while (i < s.len) : (i += 1) switch (s[i]) {
        '"' => quoted = !quoted,
        '\\' => i += @intFromBool(quoted),
        '[', '{' => if (!quoted) {
            depth += 1;
            if (depth > max_depth) return true;
        },
        ']', '}' => if (!quoted) {
            depth -|= 1;
        },
        else => {},
    };
    return false;
}

/// One message.
pub fn read(a: Allocator, text: []const u8) Allocator.Error!Message {
    if (text.len > max_message) return .{ .fault = .{ .code = .request, .text = "The message is too long: at most 16 MiB." } };
    if (tooDeep(text)) return .{ .fault = .{ .code = .request, .text = "The message is nested too deep." } };
    const v = std.json.parseFromSliceLeaky(Value, a, text, .{ .parse_numbers = true }) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else .{ .fault = .{ .code = .parse, .text = "This is not JSON." } };
    if (v == .array) return .{ .fault = .{ .code = .request, .text = "Send one message at a time: batches are not taken." } };
    if (v != .object) return .{ .fault = .{ .code = .request, .text = "This is no JSON-RPC message." } };
    const o = v.object;
    const id: ?Value = if (o.get("id")) |x| switch (x) {
        .integer, .string => x,
        .number_string => x,
        else => return .{ .fault = .{ .code = .request, .text = "id has to be a string or a whole number." } },
    } else null;
    if (!std.mem.eql(u8, str(o, "jsonrpc") orelse "", "2.0")) return .{ .fault = .{ .id = id, .code = .request, .text = "jsonrpc has to be \"2.0\"." } };
    const params: Obj = if (o.get("params")) |p| switch (p) {
        .object => |x| x,
        .null => .empty,
        else => return if (id == null) .{ .notify = .{ .method = "" } } else .{ .fault = .{ .id = id, .code = .params, .text = "params has to be an object." } },
    } else .empty;
    const method = str(o, "method") orelse {
        if (id) |i| if (o.get("result") != null or o.get("error") != null)
            return .{ .response = .{ .id = i, .result = o.get("result"), .faulted = o.get("error") != null } };
        return .{ .fault = .{ .id = id, .code = .request, .text = "method is missing." } };
    };
    if (id) |i| return .{ .request = .{ .id = i, .method = method, .params = params } };
    return .{ .notify = .{ .method = method, .params = params } };
}

pub fn same(x: Value, y: Value) bool {
    return switch (x) {
        .integer => |i| y == .integer and y.integer == i,
        .string => |s| y == .string and std.mem.eql(u8, s, y.string),
        .number_string => |s| y == .number_string and std.mem.eql(u8, s, y.number_string),
        else => false,
    };
}

pub fn fault(a: Allocator, f: Fault) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    writeFault(&out.writer, f) catch return error.OutOfMemory;
    return out.written();
}

fn writeFault(w: *std.Io.Writer, f: Fault) !void {
    try w.writeAll("{\"jsonrpc\":\"2.0\",");
    // JSON-RPC: the id is null when it could not be read, never left out
    if (f.id) |id| {
        try w.print("\"id\":{f},", .{std.json.fmt(id, .{})});
    } else {
        try w.writeAll("\"id\":null,");
    }
    try w.print("\"error\":{{\"code\":{d},\"message\":{f}}}", .{ @backingInt(f.code), std.json.fmt(f.text, .{}) });
    try w.writeAll("}");
}

/// `result`: a whole result value as JSON.
pub fn result(a: Allocator, id: Value, result_: []const u8) Allocator.Error![]const u8 {
    const id_s = try std.json.Stringify.valueAlloc(a, id, .{});
    defer a.free(id_s);
    return std.mem.concat(a, u8, &.{ "{\"jsonrpc\":\"2.0\",\"id\":", id_s, ",\"result\":", result_, "}" });
}

/// `params`: a whole params value as JSON. No id: a notification.
pub fn notify(a: Allocator, method: []const u8, params: []const u8) Allocator.Error![]const u8 {
    const name = try std.json.Stringify.valueAlloc(a, method, .{});
    defer a.free(name);
    return std.mem.concat(a, u8, &.{ "{\"jsonrpc\":\"2.0\",\"method\":", name, ",\"params\":", params, "}" });
}

/// `id_json`: an id as JSON, already made. `params`: a whole params value as JSON.
pub fn request(a: Allocator, id_json: []const u8, method: []const u8, params: []const u8) Allocator.Error![]const u8 {
    const name = try std.json.Stringify.valueAlloc(a, method, .{});
    defer a.free(name);
    return std.mem.concat(a, u8, &.{ "{\"jsonrpc\":\"2.0\",\"id\":", id_json, ",\"method\":", name, ",\"params\":", params, "}" });
}

test "acp wire: requests, notifications, answers and what is not one" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const has = std.testing.expect;
    const r = (try read(a, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/prompt\",\"params\":{\"sessionId\":\"s1\"}}")).request;
    try has(r.id.integer == 3 and std.mem.eql(u8, r.method, "session/prompt") and std.mem.eql(u8, str(r.params, "sessionId").?, "s1"));
    const n = (try read(a, "{\"jsonrpc\":\"2.0\",\"method\":\"session/cancel\",\"params\":{\"sessionId\":\"s1\"}}")).notify;
    try has(std.mem.eql(u8, n.method, "session/cancel"));
    const resp = (try read(a, "{\"jsonrpc\":\"2.0\",\"id\":\"zinc-req-1\",\"result\":{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"allow_once\"}}}")).response;
    try has(resp.id.string.len == 10 and !resp.faulted and resp.result.?.object.get("outcome") != null);
    const bad = (try read(a, "{\"jsonrpc\":\"2.0\",\"id\":\"x\",\"error\":{\"code\":1,\"message\":\"no\"}}")).response;
    try has(bad.faulted and bad.result == null);
    const T = struct { []const u8, ?Code };
    for ([_]T{
        .{ "", .parse },
        .{ "{\"a\":", .parse },
        .{ "\xff\xfe", .parse },
        .{ "[]", .request },
        .{ "7", .request },
        .{ "{\"id\":1,\"method\":\"ping\"}", .request },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":null,\"method\":\"ping\"}", .request },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1.5,\"method\":\"ping\"}", .request },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1}", .request },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"x\",\"params\":[]}", .params },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"x\",\"params\":{\"protocolVersion\":1}}", null },
    }) |t| {
        const m = try read(
            a,
            t[0],
        );
        errdefer std.debug.print("{s}\n", .{t[0]});
        if (t[1]) |code| try std.testing.expectEqual(code, m.fault.code) else try has(m == .request);
    }
    const nest: [5000]u8 = @splat('[');
    try std.testing.expectEqual(Code.request, (try read(a, &nest)).fault.code);
    var long_ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer long_ar.deinit();
    const long = try long_ar.allocator().alloc(u8, max_message + 1);
    @memset(long, ' ');
    try std.testing.expectEqual(Code.request, (try read(a, long)).fault.code);
    // a notification with params that are no object is nothing, and a fault whose id could
    // not be read says so with null
    try has((try read(
        a,
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/cancel\",\"params\":[]}",
    )).notify.method.len == 0);
    const f = try fault(a, .{ .code = .parse, .text = "no \"id\" here" });
    try has(std.mem.indexOf(u8, f, "\"id\":null") != null);
    try has((try std.json.parseFromSliceLeaky(Value, a, f, .{})).object.get("id").? == .null);
    const ok = try result(a, .{ .string = "a\"b" }, "{\"stopReason\":\"end_turn\"}");
    const v = (try std.json.parseFromSliceLeaky(Value, a, ok, .{})).object;
    try std.testing.expectEqualStrings("a\"b", v.get("id").?.string);
    try std.testing.expectEqualStrings("end_turn", v.get("result").?.object.get("stopReason").?.string);
    try has(same(.{ .integer = 3 }, .{ .integer = 3 }) and !same(.{ .integer = 3 }, .{ .string = "3" }));
}
