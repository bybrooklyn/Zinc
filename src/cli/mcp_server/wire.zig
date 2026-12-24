//! MCP's messages for a server that others connect to (docs/29): JSON-RPC in, JSON-RPC out,
//! without a transport. Both ways of talking are here: since 2026-07-28 each request says its
//! version and what the client can do in `_meta`, and there is no greeting; before that a client
//! begins with `initialize`. One server may speak both at once (the revision's own matrix).
const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Obj = std.json.ObjectMap;

pub const modern = "2026-07-28";
pub const greeted = [_][]const u8{ "2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05" };
const all_versions = "[\"" ++ modern ++ "\",\"2025-11-25\",\"2025-06-18\",\"2025-03-26\",\"2024-11-05\"]";

pub const max_message = 1 << 20; // a task is text; files stay where they are
const max_depth = 64;

const pre = "io.modelcontextprotocol/";

pub const Code = enum(i32) {
    parse = -32700,
    request = -32600,
    method = -32601,
    params = -32602,
    internal = -32603,
    header = -32020, // the HTTP headers say something else than the body
    version = -32022,
};

pub const Era = enum { modern, greeting };

pub const Request = struct {
    id: Value, // a string or a whole number
    method: []const u8,
    params: Obj = .empty,
    era: Era,
    progress: ?Value = null, // the client's token, when it wants to hear how far it is
    version: []const u8 = "", // as `_meta` has it

    /// The task's own arguments.
    pub fn args(r: *const Request) Obj {
        const v = r.params.get("arguments") orelse return .empty;
        return if (v == .object) v.object else .empty;
    }

    pub fn name(r: *const Request) []const u8 {
        return str(r.params, "name") orelse "";
    }
};

pub const Fault = struct { id: ?Value = null, code: Code, text: []const u8, era: Era = .greeting, asked: []const u8 = "" };

pub const Message = union(enum) {
    request: Request,
    cancel: Value, // the request to stop
    nothing, // another notification, or an answer: none is due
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

/// One message. `known`: the client greeted, or its transport vouches for its version.
pub fn read(a: Allocator, text: []const u8, known: bool) Allocator.Error!Message {
    if (text.len > max_message) return .{ .fault = .{ .code = .request, .text = "The message is too long: at most 1 MiB." } };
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
    const method = str(o, "method") orelse return if (o.get("result") != null or o.get("error") != null) .nothing else .{ .fault = .{ .id = id, .code = .request, .text = "method is missing." } };
    const params: Obj = if (o.get("params")) |p| switch (p) {
        .object => |x| x,
        .null => .empty,
        else => return if (id == null) .nothing else .{ .fault = .{ .id = id, .code = .params, .text = "params has to be an object." } },
    } else .empty;
    if (id == null) {
        if (!std.mem.eql(u8, method, "notifications/cancelled")) return .nothing;
        const x = params.get("requestId") orelse return .nothing;
        return if (x == .integer or x == .string or x == .number_string) .{ .cancel = x } else .nothing;
    }
    var r: Request = .{ .id = id.?, .method = method, .params = params, .era = .greeting };
    const meta: Obj = if (params.get("_meta")) |m| if (m == .object) m.object else .empty else .empty;
    if (meta.get("progressToken")) |t| if (t == .string or t == .integer or t == .number_string) {
        r.progress = t;
    };
    if (meta.get(pre ++ "protocolVersion")) |x| {
        r.era = .modern;
        const bad: Fault = .{ .id = id, .code = .params, .text = "_meta needs " ++ pre ++ "protocolVersion (a string) and " ++ pre ++ "clientCapabilities (an object).", .era = .modern };
        if (x != .string) return .{ .fault = bad };
        r.version = x.string;
        if (!std.mem.eql(u8, x.string, modern)) return .{ .fault = .{ .id = id, .code = .version, .text = "Unsupported protocol version", .era = .modern, .asked = x.string } };
        const caps = meta.get(pre ++ "clientCapabilities") orelse return .{ .fault = bad };
        if (caps != .object) return .{ .fault = bad };
    } else if (!known and !std.mem.eql(u8, method, "initialize") and !std.mem.eql(u8, method, "ping")) {
        return .{ .fault = .{ .id = id, .code = .params, .text = "Say your version first: with " ++ pre ++ "protocolVersion and " ++ pre ++ "clientCapabilities in _meta (" ++ modern ++ "), or with initialize (2025-11-25 and before)." } };
    }
    return .{ .request = r };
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
    if (f.id) |id| try w.print("\"id\":{f},", .{std.json.fmt(id, .{})}); // (left out when none could be read)
    try w.print("\"error\":{{\"code\":{d},\"message\":{f}", .{ @backingInt(f.code), std.json.fmt(f.text, .{}) });
    if (f.code == .version) try w.print(",\"data\":{{\"supported\":" ++ all_versions ++ ",\"requested\":{f}}}", .{std.json.fmt(f.asked, .{})});
    try w.writeAll("}}");
}

/// `fields`: the result's own, as JSON without the braces. `kept`: a list the client may keep.
pub fn answer(a: Allocator, r: *const Request, fields: []const u8, kept: bool) Allocator.Error![]const u8 {
    const id = try std.json.Stringify.valueAlloc(a, r.id, .{});
    if (r.era == .greeting) return std.mem.concat(a, u8, &.{ "{\"jsonrpc\":\"2.0\",\"id\":", id, ",\"result\":{", fields, "}}" });
    return std.mem.concat(a, u8, &.{ "{\"jsonrpc\":\"2.0\",\"id\":", id, ",\"result\":{\"resultType\":\"complete\",", fields, if (fields.len > 0) "," else "", if (kept) "\"ttlMs\":3600000,\"cacheScope\":\"public\"," else "", "\"_meta\":{\"" ++ pre ++ "serverInfo\":" ++ me ++ "}}}" });
}

const build_info = @import("build_info");
const me = "{\"name\":\"zinc\",\"title\":\"Zinc\",\"version\":\"" ++ build_info.version ++ "\"}";

pub fn note(a: Allocator, token: Value, n: u64, text: []const u8) Allocator.Error![]const u8 {
    return std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = "notifications/progress", .params = .{ .progressToken = token, .progress = n, .message = text } }, .{});
}

const how_to = "Zinc is a coding agent on this user's own computer, with a local model: slower than you, and free. Give it whole pieces of work, with all it must know.";

/// Everything but tools/call, which takes time. Null: that one.
pub fn direct(a: Allocator, r: *const Request, tools: []const u8) Allocator.Error!?[]const u8 {
    const eql = std.mem.eql;
    if (eql(u8, r.method, "tools/call")) return null;
    if (eql(u8, r.method, "tools/list")) return try answer(a, r, tools, true);
    const caps = "\"capabilities\":{\"tools\":{}},\"instructions\":\"" ++ how_to ++ "\"";
    if (r.era == .modern) {
        if (eql(u8, r.method, "server/discover")) return try answer(a, r, "\"supportedVersions\":[\"" ++ modern ++ "\"]," ++ caps, true);
    } else {
        if (eql(u8, r.method, "ping")) return try answer(a, r, "", false);
        if (eql(u8, r.method, "initialize")) {
            const want = str(r.params, "protocolVersion") orelse "";
            const v = for (greeted) |x| {
                if (eql(u8, x, want)) break x;
            } else greeted[0];
            return try answer(a, r, try std.mem.concat(a, u8, &.{ "\"protocolVersion\":\"", v, "\",\"serverInfo\":" ++ me ++ "," ++ caps }), false);
        }
    }
    return try fault(a, .{ .id = r.id, .code = .method, .text = "Method not found", .era = r.era });
}

test "mcp server: messages, both ways of talking, and what is not one" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const has = std.testing.expect;
    const meta = "\"_meta\":{\"progressToken\":7,\"" ++ pre ++ "protocolVersion\":\"2026-07-28\",\"" ++ pre ++ "clientCapabilities\":{}}";
    const r = (try read(a, "{\"jsonrpc\":\"2.0\",\"id\":\"a\",\"method\":\"tools/call\",\"params\":{\"name\":\"look\",\"arguments\":{\"folder\":\"/p\"}," ++ meta ++ "}}", false)).request;
    try has(r.era == .modern and r.progress.?.integer == 7 and std.mem.eql(u8, r.name(), "look") and std.mem.eql(u8, str(r.args(), "folder").?, "/p"));
    const T = struct { []const u8, bool, ?Code };
    for ([_]T{
        .{ "", false, .parse },
        .{ "{\"a\":", false, .parse },
        .{ "\xff\xfe\x00", false, .parse },
        .{ "[]", false, .request },
        .{ "7", false, .request },
        .{ "{\"id\":1,\"method\":\"ping\"}", false, .request },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":null,\"method\":\"ping\"}", false, .request },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1.5,\"method\":\"ping\"}", false, .request },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1}", false, .request },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\",\"params\":[]}", true, .params },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}", false, .params }, // who is it?
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}", true, null },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\"}", false, null },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\",\"params\":{\"_meta\":{\"" ++ pre ++ "protocolVersion\":\"2026-07-28\"}}}", true, .params },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\",\"params\":{\"_meta\":{\"" ++ pre ++ "protocolVersion\":\"1900-01-01\"}}}", true, .version },
    }) |t| {
        const m = try read(a, t[0], t[1]);
        errdefer std.debug.print("{s}\n", .{t[0]});
        if (t[2]) |code| try std.testing.expectEqual(code, m.fault.code) else try has(m == .request);
    }
    const nest: [5000]u8 = @splat('[');
    try std.testing.expectEqual(Code.request, (try read(a, &nest, true)).fault.code);
    const long = try a.alloc(u8, max_message + 1);
    @memset(long, ' ');
    try std.testing.expectEqual(Code.request, (try read(a, long, true)).fault.code);
    try has((try read(a, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":3}}", true)).cancel.integer == 3);
    for ([_][]const u8{ "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}", "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}", "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{}}" }) |s| try has((try read(a, s, true)) == .nothing);
    // a version nobody knows is told what there is; an id that could not be read is left out
    const f = try fault(a, (try read(a, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"x\",\"params\":{\"_meta\":{\"" ++ pre ++ "protocolVersion\":\"\\\"9\"}}}", true)).fault);
    const v = (try std.json.parseFromSliceLeaky(Value, a, f, .{})).object.get("error").?.object;
    try std.testing.expectEqual(@as(i64, -32022), v.get("code").?.integer);
    try std.testing.expectEqualStrings("\"9", v.get("data").?.object.get("requested").?.string);
    try std.testing.expectEqual(@as(usize, 5), v.get("data").?.object.get("supported").?.array.items.len);
    try has(std.mem.indexOf(u8, try fault(a, (try read(a, "{", true)).fault), "\"id\"") == null);
}

test "mcp server: a greeting gets the version it asked for, or the newest of those; discover gets the new one" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][2][]const u8{ .{ "2025-06-18", "2025-06-18" }, .{ "2024-11-05", "2024-11-05" }, .{ "2099-01-01", "2025-11-25" }, .{ modern, "2025-11-25" } }) |t| {
        const r = (try read(a, try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"initialize\",\"params\":{{\"protocolVersion\":\"{s}\"}}}}", .{t[0]}), false)).request;
        const v = (try std.json.parseFromSliceLeaky(Value, a, (try direct(a, &r, "")).?, .{})).object.get("result").?.object;
        try std.testing.expectEqualStrings(t[1], v.get("protocolVersion").?.string);
        try std.testing.expect(v.get("resultType") == null and v.get("capabilities").?.object.get("tools") != null);
    }
    const r = (try read(a, "{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"server/discover\",\"params\":{\"_meta\":{\"" ++ pre ++ "protocolVersion\":\"2026-07-28\",\"" ++ pre ++ "clientCapabilities\":{}}}}", false)).request;
    const v = (try std.json.parseFromSliceLeaky(Value, a, (try direct(a, &r, "")).?, .{})).object.get("result").?.object;
    try std.testing.expectEqualStrings("complete", v.get("resultType").?.string);
    for ([_][]const u8{ "supportedVersions", "ttlMs", "cacheScope", "instructions", "_meta" }) |k| try std.testing.expect(v.get(k) != null);
}
